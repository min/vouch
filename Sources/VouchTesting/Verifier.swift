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
    /// Whether the answer can depend on the event.
    let readsEvent: Bool

    public init(
        _ name: String,
        check: @escaping @Sendable (M.State, VerificationEvent<M.Intent, M.Work>, M.State) -> Bool
    ) {
        self.name = name
        self.check = check
        readsEvent = true
    }

    /// A rule about the states before and after a step only.
    init(states name: String, check: @escaping @Sendable (M.State, M.State) -> Bool) {
        self.name = name
        self.check = { before, _, after in check(before, after) }
        readsEvent = false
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
    /// Work that was cancelled, but whose result is still on its way (`simulateCancelRaces()`). It no longer runs.
    package let lateCounts: [M.Work: Int]

    public init(
        stepIndex: Int,
        event: VerificationEvent<M.Intent, M.Work>,
        state: M.State,
        inFlight: Set<M.Work>,
        inFlightCounts: [M.Work: Int]? = nil,
        proofKey: M.ProofKey? = nil
    ) {
        self.init(
            stepIndex: stepIndex, event: event, state: state, inFlight: inFlight, inFlightCounts: inFlightCounts,
            proofKey: proofKey, lateCounts: [:]
        )
    }

    package init(
        stepIndex: Int,
        event: VerificationEvent<M.Intent, M.Work>,
        state: M.State,
        inFlight: Set<M.Work>,
        inFlightCounts: [M.Work: Int]?,
        proofKey: M.ProofKey?,
        lateCounts: [M.Work: Int]
    ) {
        self.lateCounts = lateCounts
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
    /// `false` when liveness properties were declared but not checked: exploration was truncated (liveness cannot be
    /// decided on a partial graph), the proof turns them off, or the run ended at another violation first.
    public let livenessChecked: Bool
    /// How many generated successor states had the same ``StateMachine/ProofKey`` as an already-explored
    /// state while differing from it as a full `State`. Those states had their invariants checked but were
    /// not explored further. Always `0` when `ProofKey` is the state itself. Counted on runs that pass or that end at a
    /// liveness rule.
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

        func appendLimits() {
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
        }

        func appendBoundNotes() {
            appendLimits()
            if projectedStatesMerged > 0 {
                lines.append(
                    "      NOTE: state identity uses a custom ProofKey; \(projectedStatesMerged) generated "
                        + "state(s) differed from an already-explored state with the same key and were not "
                        + "explored separately. Sound only if the key holds everything the reducer branches on."
                )
            }
            if !livenessChecked {
                let reason = truncatingBounds.isEmpty ? "this proof turns them off" : "exploration was truncated"
                lines.append("      NOTE: liveness properties were NOT checked (\(reason)).")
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
        appendLimits()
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
                lines.append("   \(fxChanged ? "*" : " ") inFlight = [\(workList(step.inFlightCounts))]")
            }
            if !step.lateCounts.isEmpty {
                lines.append("     cancelled, result still on its way = [\(workList(step.lateCounts))]")
            }
            prevInFlight = step.inFlightCounts
        }

        if let loopStart = ce.loopStartIndex {
            lines.append("  --> loops back to State \(loopStart + 1)")
        }
        if ce.loopStartIndex != nil, projectedStatesMerged > 0 {
            lines.append(
                "  Each state shown may stand for others with the same ProofKey, so the reducer need not give exactly these."
            )
        }

        return lines.joined(separator: "\n")
    }

    private func workList(_ counts: [M.Work: Int]) -> String {
        counts.map { work, count in
            let label = formatTraceLabel("\(work)", machineName: machineName)
            return count > 1 ? "\(label) x\(count)" : label
        }
        .sorted()
        .joined(separator: ", ")
    }

    private func reflectStructFields(_ value: Any) -> [(String, String)]? {
        reflectKeyFields(value, machineName: machineName)
    }

    /// How `intent` is written in Swift, as far as its description says: a number, a text, or a case.
    private func source(of intent: M.Intent) -> String {
        switch intent {
        case let text as String: text.debugDescription
        case is any BinaryInteger, is any BinaryFloatingPoint, is Bool: "\(intent)"
        default: ".\(intent)"
        }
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
                lines.append("    _ = machine.reduce(&state, intent: \(source(of: intent)))")
            case .cancelled(let original, let cancelIntent):
                lines.append("    // Cancelled intent: \(original)")
                lines.append("    _ = machine.reduce(&state, intent: \(source(of: cancelIntent)))")
            case .workCompleted(let work, let intent):
                lines.append("    // Work completed: \(work)")
                lines.append("    _ = machine.reduce(&state, intent: \(source(of: intent)))")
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
    /// - Liveness assumes only that each task that can end does so, unless it is cancelled: non-streaming work
    ///   completes, and a stream with terminal outcomes delivers one of them. User intents, cancellations, and
    ///   stream emissions are never assumed to happen.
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
            hasTerminalOverride: nil,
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
        hasTerminalOverride: plan.hasTerminalOverride,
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
        /// What became of the tasks in flight, for rules about time.
        let moves: Moves
        let target: Int
    }

    /// One running task among those its dispatch started.
    struct DispatchMember: Hashable, Sendable {
        let work: M.Work
        /// What the stream has sent so far, for `maxStreamEmissions`. Always 0 for other work.
        var emitted = 0
    }

    /// A task that has not ended.
    struct InFlightEntry: Hashable, Sendable {
        enum Phase: Hashable, Sendable {
            case running
            /// Cancelled by the step that is being worked out. No state holds such a task.
            case cancelled
            /// Cancelled, but its result was already on its way (`allowCancelRaces`). It is no longer registered with
            /// the runtime, so it cannot be cancelled again; it can only deliver its late outcome once.
            case late
        }

        var member: DispatchMember
        /// The intent that started it, or `nil` when no cancellation can tell.
        let originIntent: M.Intent?
        var phase = Phase.running
        /// All the tasks of this one's dispatch that still run, itself included. Cancelling a handle cancels them
        /// together. `nil` when it runs alone, or when nothing can cancel the dispatch from outside.
        ///
        /// It holds what runs and no number, so that two dispatches running the same work are one case to explore.
        var dispatch: [DispatchMember: Int]?
        /// Its place in the order of launch, as far as that order counts: one `cancel(where:)` sends the cancellation
        /// intents of several origins in that order. Neighbours that look the same there share a place.
        var place = 0

        var work: M.Work {
            member.work
        }

        var isLate: Bool {
            phase == .late
        }
    }

    /// Multiset of in-flight work. The runtime keys every launched task by its own identity, so two
    /// identical `(work, originIntent)` items are two tasks that complete independently.
    struct InFlightBag: Hashable, Sendable {
        private(set) var counts: [InFlightEntry: Int] = [:]
        private(set) var total = 0

        var distinctEntries: [InFlightEntry] {
            Array(counts.keys)
        }

        private func workCounts(_ phase: InFlightEntry.Phase) -> [M.Work: Int] {
            var out: [M.Work: Int] = [:]
            for (entry, count) in counts where entry.phase == phase {
                out[entry.work, default: 0] += count
            }
            return out
        }

        /// Copies that still run, without those that were cancelled and whose result is still on its way.
        var registeredCounts: [M.Work: Int] {
            workCounts(.running)
        }

        /// Copies that were cancelled and whose result is still on its way.
        var lateCounts: [M.Work: Int] {
            workCounts(.late)
        }

        var distinctWork: Set<M.Work> {
            Set(counts.keys.map(\.work))
        }

        /// Origins of work that is still registered (and therefore still cancellable), in the order of launch.
        var originIntents: [M.Intent] {
            var places: [M.Intent: Int] = [:]
            for entry in counts.keys where entry.phase == .running {
                if let origin = entry.originIntent {
                    places[origin] = min(places[origin] ?? .max, entry.place)
                }
            }
            return places.sorted { first, second in
                first.value == second.value ? "\(first.key)" < "\(second.key)" : first.value < second.value
            }.map(\.key)
        }

        mutating func insert(_ entry: InFlightEntry, count: Int = 1) {
            counts[entry, default: 0] += count
            total += count
        }

        fileprivate mutating func remove(_ entry: InFlightEntry, count: Int = 1) {
            let left = counts[entry, default: 0] - count
            counts[entry] = left > 0 ? left : nil
            total -= count
        }
    }

    /// What the tasks of each kind in one state are in the next: `nil` stands for ended. Several answers when tasks of
    /// that kind fare differently. A kind that is not mentioned stays as it is.
    typealias Moves = [InFlightEntry: Set<InFlightEntry?>]

    /// The work in flight while one step is worked out, and what became of the tasks from before it.
    struct InFlightChange {
        private(set) var bag: InFlightBag
        private(set) var moves: Moves = [:]
        /// What was in flight before the step.
        private let origin: InFlightBag
        /// Whether `moves` is wanted. Only rules about time need it.
        let tracksTasks: Bool

        init(_ bag: InFlightBag, tracksTasks: Bool) {
            self.bag = bag
            origin = bag
            self.tracksTasks = tracksTasks
        }

        /// What `count` equal tasks became: `to` is `nil` for tasks that are gone.
        private struct Move {
            let from: InFlightEntry
            let count: Int
            let to: InFlightEntry?
        }

        private mutating func apply(_ changes: [Move]) {
            guard !changes.isEmpty else { return }
            if tracksTasks {
                var step: Moves = [:]
                var moved: [InFlightEntry: Int] = [:]
                for change in changes {
                    step[change.from, default: []].insert(change.to)
                    moved[change.from, default: 0] += change.count
                }
                for (entry, count) in moved where count < bag.counts[entry, default: 0] {
                    step[entry]?.insert(entry)
                }
                follow(step)
            }
            for change in changes {
                bag.remove(change.from, count: change.count)
            }
            for change in changes {
                if let to = change.to { bag.insert(to, count: change.count) }
            }
        }

        private mutating func follow(_ step: Moves) {
            for (start, now) in moves {
                moves[start] = now.reduce(into: []) { out, entry in
                    guard let entry else { return _ = out.insert(nil) }
                    out.formUnion(step[entry] ?? [entry])
                }
            }
            for (entry, next) in step where moves[entry] == nil && origin.counts[entry] != nil {
                moves[entry] = next
            }
        }

        /// Work of which this step cancelled every copy that was left.
        var fullyCancelledWork: Set<M.Work> {
            let cancelled = Set(bag.counts.keys.filter { $0.phase == .cancelled }.map(\.work))
            return cancelled.subtracting(bag.counts.keys.filter { $0.phase != .cancelled }.map(\.work))
        }

        /// One task of `entry` ended (`nil`) or became `member`.
        mutating func replace(_ entry: InFlightEntry, with member: DispatchMember?) {
            var changed = entry
            guard var rest = entry.dispatch else {
                if let member { changed.member = member }
                return apply([Move(from: entry, count: 1, to: member == nil ? nil : changed)])
            }
            Self.take(entry.member, from: &rest)
            let siblings = rest
            if let member { rest[member, default: 0] += 1 }
            changed.dispatch = Self.dispatch(rest)
            var changes: [Move] = siblings.map { sibling, count in
                var before = entry
                var after = changed
                before.member = sibling
                after.member = sibling
                return Move(from: before, count: count, to: after)
            }
            if let member { changed.member = member }
            changes.append(Move(from: entry, count: 1, to: member == nil ? nil : changed))
            apply(changes)
        }

        private static func take(_ member: DispatchMember, from members: inout [DispatchMember: Int]) {
            let left = members[member, default: 1] - 1
            members[member] = left > 0 ? left : nil
        }

        private static func dispatch(_ members: [DispatchMember: Int]) -> [DispatchMember: Int]? {
            members.values.reduce(0, +) > 1 ? members : nil
        }

        private static func cancelled(_ entry: InFlightEntry) -> InFlightEntry {
            var entry = entry
            entry.phase = .cancelled
            return entry
        }

        /// Cancels the running tasks for which `isCancelled` holds.
        mutating func cancel(where isCancelled: (InFlightEntry) -> Bool) {
            apply(bag.counts.compactMap { entry, count in
                guard entry.phase == .running else { return nil }
                guard !isCancelled(entry) else { return Move(from: entry, count: count, to: Self.cancelled(entry)) }
                guard let dispatch = entry.dispatch else { return nil }
                var kept = entry
                kept.dispatch = Self.dispatch(dispatch.filter { member, _ in
                    var sibling = entry
                    sibling.member = member
                    return !isCancelled(sibling)
                })
                return kept == entry ? nil : Move(from: entry, count: count, to: kept)
            })
        }

        /// Cancels one dispatch that has a task like `entry`.
        mutating func cancelDispatch(of entry: InFlightEntry) {
            apply((entry.dispatch ?? [entry.member: 1]).map { member, count in
                var sibling = entry
                sibling.member = member
                return Move(from: sibling, count: count, to: Self.cancelled(sibling))
            })
        }

        /// Adds the tasks that one dispatch of `intent` starts.
        mutating func start(_ started: [M.Work], from intent: M.Intent?, cancelledTogether: Bool) {
            let members = started.map { DispatchMember(work: $0) }
            let dispatch = cancelledTogether ? Self
                .dispatch(Dictionary(members.map { ($0, 1) }, uniquingKeysWith: +)) : nil
            for member in members {
                bag.insert(InFlightEntry(member: member, originIntent: intent, dispatch: dispatch, place: .max))
            }
        }

        /// Gives out the lowest places again. `sign` is what the order shows of an origin, or `nil` for nothing. There
        /// are places only if there are several signs.
        mutating func renumber(_ sign: (M.Intent) -> M.Intent?) {
            let signs = Dictionary(uniqueKeysWithValues: bag.counts.keys.compactMap { entry in
                entry.phase == .running ? entry.originIntent.flatMap(sign).map { (entry, $0) } : nil
            })
            let ordered = signs.sorted { $0.key.place < $1.key.place }
            var place = 0
            var places: [Int: Int] = [:]
            if Set(signs.values).count > 1 {
                for (index, entry) in ordered.enumerated() {
                    if index > 0, entry.value != ordered[index - 1].value { place += 1 }
                    places[entry.key.place] = place
                }
            }
            apply(bag.counts.compactMap { entry, count in
                guard entry.phase == .running else { return nil }
                var moved = entry
                moved.place = signs[entry] == nil ? 0 : places[entry.place] ?? 0
                return moved == entry ? nil : Move(from: entry, count: count, to: moved)
            })
        }

        /// The tasks that this step cancelled and that can still deliver a result, as they are from now on. `late`
        /// gives what such a task still is, or `nil` when it has nothing to deliver.
        func lateCandidates(_ late: (InFlightEntry) -> InFlightEntry?) -> [InFlightEntry: Int] {
            var out: [InFlightEntry: Int] = [:]
            for (entry, count) in bag.counts where entry.phase == .cancelled {
                if let late = late(entry) { out[late, default: 0] += count }
            }
            return out
        }

        /// This change once `arriving` is chosen among the late candidates and the other cancelled tasks are gone.
        func settled(_ arriving: [InFlightEntry: Int], _ late: (InFlightEntry) -> InFlightEntry?) -> Self {
            var out = self
            var step: Moves = [:]
            let candidates = tracksTasks ? lateCandidates(late) : [:]
            for (entry, count) in bag.counts where entry.phase == .cancelled {
                if tracksTasks {
                    let after = late(entry)
                    let chosen = after.map { arriving[$0, default: 0] } ?? 0
                    if let after, chosen > 0 { step[entry, default: []].insert(after) }
                    if chosen == 0 || chosen < after.map({ candidates[$0, default: 0] }) ?? 0 {
                        step[entry, default: []].insert(nil)
                    }
                }
                out.bag.remove(entry, count: count)
            }
            if !step.isEmpty { out.follow(step) }
            for (entry, count) in arriving {
                out.bag.insert(entry, count: count)
            }
            return out
        }
    }

    /// A state that another one with the same key stands for, and how the search came to it.
    private struct MergedState {
        let from: Int
        let event: Event
        let state: Snapshot
        let depth: Int
    }

    struct SnapshotKey: Hashable, Sendable {
        let proofKey: M.ProofKey
        let entries: InFlightBag
        /// Tracks how many times each budgeted `Action(..., maxTimes:)` rule has fired.
        let actionCounts: [Int]
        /// Origins that one `cancel(where:)` cancelled and whose `cancellationIntent` is still to be delivered.
        /// The runtime delivers them one after another in this order, and nothing else happens in between.
        var pendingCancellations: [M.Intent] = []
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

        var pendingCancellations: [M.Intent] {
            key.pendingCancellations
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
        /// What became of the tasks in flight, for rules about time.
        let moves: Moves
        /// Whether the step started work, which can look the same as work that it replaced.
        let startsWork: Bool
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
        /// There were more choices of what to cancel, or of what still arrives, than were followed.
        var choicesLeftOut = false
    }

    struct IntentText: Hashable {
        let intent: M.Intent
        let text: String

        init(_ intent: M.Intent) {
            self.intent = intent
            text = "\(intent)"
        }
    }

    let machine: M
    let actionRules: [ProofPlan<M>.ActionRule]?
    let outcomeOverride: (@Sendable (M.Work) -> [M.Intent])?
    let terminalOutcomeOverride: (@Sendable (M.Work) -> [M.Intent])?
    /// Whether the proof itself gives the outcomes, or the outcomes at the end of a stream, of this work.
    let hasOutcomeOverride: (@Sendable (M.Work) -> Bool)?
    let hasTerminalOverride: (@Sendable (M.Work) -> Bool)?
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
        // The state that satisfied each `mustReach` rule, or the one that stands for it.
        var witnesses: [Int: Int?] = [:]

        // Asked of each state, not only of the first: a field can hold its first ignored value later.
        var hasProofIgnored: [Int: Bool] = [:]
        var projectedStatesMerged = 0

        // Whether `snap` is more than another way to reach snapshot `id`: a different state with the same key.
        func isMerged(_ snap: Snapshot, into id: Int) -> Bool {
            // Also with the default key type: `proofKey(for:)` can still leave something out.
            if snapshots[id].state != snap.state { return true }
            return holdsIgnored(id) && PresentationDiff.proofIgnoredDiffers(snapshots[id].state, snap.state)
        }

        func holdsIgnored(_ id: Int) -> Bool {
            if let known = hasProofIgnored[id] { return known }
            let holds = PresentationDiff.containsProofIgnored(snapshots[id].state)
            hasProofIgnored[id] = holds
            return holds
        }

        // Like `isMerged`, but also when it cannot be told: an ignored value need not be `Equatable`.
        func mayDiffer(_ snap: Snapshot, from id: Int) -> Bool {
            snapshots[id].state != snap.state || (holdsIgnored(id)
                && PresentationDiff.proofIgnoredDiffers(snapshots[id].state, snap.state, orCannotTell: true))
        }

        // Looks whether `state` is one that a `mustReach` rule still waits for. `id` is the state that stands for it,
        // or
        // `nil` when `maxStates` left no room.
        func look(at state: M.State, id: Int?) {
            for (index, expectation) in reachability.enumerated()
                where witnesses[index] == nil && expectation.predicate(state) {
                witnesses[index] = .some(id)
            }
        }

        func intern(_ snap: Snapshot, d: Int, p: (Int, Event)? = nil) -> (Int, Bool) {
            if let id = snapshotToId[snap.key] {
                if isMerged(snap, into: id) {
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
                inFlight: Set(snap.entries.registeredCounts.keys),
                inFlightCounts: snap.entries.registeredCounts,
                proofKey: snap.key.proofKey,
                lateCounts: snap.entries.lateCounts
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

        func trace(to id: Int, then event: Event, _ next: Snapshot) -> [VerificationStep<M>] {
            let steps = trace(to: id)
            return steps + [step(steps.count, event, next)]
        }

        // Unexpanded nodes sitting at the depth cap that still have outgoing transitions.
        var depthCutNodes: Set<Int> = []
        // Merged states on which step rules are checked, by the node they were merged into, with the least depth at
        // which
        // each was found. Kept only with a depth limit.
        var mergedDepths: [Int: [(state: M.State, depth: Int)]] = [:]
        // Whether the depth limit kept step rules from being checked on a merged state.
        var depthCutSteps: Bool {
            guard let most = options.maxDepth else { return false }
            return mergedDepths.values.contains { $0.contains { $0.depth >= most } }
        }

        // The place of `state` in `mergedDepths[id]`. Only the latest ones are looked at, so that many of them do not
        // take long: more checks than needed do no harm.
        func indexOfMerged(_ state: M.State, into id: Int) -> Int? {
            let known = mergedDepths[id, default: []]
            return known.indices.suffix(50).first { index in
                known[index].state == state
                    && !PresentationDiff.proofIgnoredDiffers(known[index].state, state, orCannotTell: true)
            }
        }

        // Whether step rules are still to be checked on `state`, which was merged into node `id`.
        func isToCheck(_ state: M.State, mergedInto id: Int, depth: Int) -> Bool {
            guard options.maxDepth != nil else { return true }
            guard let same = indexOfMerged(state, into: id) else {
                mergedDepths[id, default: []].append((state, depth))
                return true
            }
            guard let known = mergedDepths[id]?[same].depth, depth < known else { return false }
            mergedDepths[id]?[same].depth = depth
            return true
        }

        func stats(transitions: Int, maxDepth: Int, hitLimit: Bool) -> ModelCheckStatistics {
            ModelCheckStatistics(
                distinctStates: snapshots.count,
                transitionsExplored: transitions,
                maxDepthReached: maxDepth,
                durationSeconds: Date().timeIntervalSince(startTime),
                hitStateLimit: hitLimit,
                hitDepthLimit: !depthCutNodes.isEmpty || depthCutSteps
            )
        }

        let initialCounts = Array(repeating: 0, count: actionRules?.count ?? 0)
        let initSnap = Snapshot(
            state: machine.initialState,
            key: SnapshotKey(
                proofKey: machine.proofKey(for: machine.initialState),
                entries: InFlightBag(),
                actionCounts: initialCounts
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
                statistics: stats(transitions: 0, maxDepth: 0, hitLimit: false),
                livenessChecked: liveness.isEmpty
            )
        }

        for inv in invariants where !inv.check(initSnap.state) {
            return VerificationResult(
                machineName: name,
                passed: false,
                counterexample: VerificationTrace(kind: .invariant, propertyName: inv.name, steps: trace(to: initId)),
                statistics: stats(transitions: 0, maxDepth: 0, hitLimit: false),
                livenessChecked: liveness.isEmpty
            )
        }

        // Merged states, in the place where the search would follow them. Only the step rules are checked on them.
        var merged: [Int: MergedState] = [:]
        var mergedCount = 0

        // What is still to be looked at: nodes, and as negative numbers the merged states.
        var frontier = [initId]
        var head = 0
        var transitionsExplored = 0
        var maxDepthReached = 0
        var hitLimit = false
        var choicesLeftOut = false
        var inFlightCapHit = false
        var streamCapHit = false
        var externalCancellationSkipped = false
        var dynamicOutcomesAssumed = false
        var workOutcomesSlicedAtRuntime = false
        // `true` once what a node's transitions say about limits and unusable work was noted.
        var examined: Set<Int> = []
        // What the proof asks about states that others were merged into.
        var views: [Int: ProofView] = [:]
        let needEdges = options.checkLiveness && !liveness.isEmpty

        func boundsReached() -> [ExplorationBound] {
            var bounds: [ExplorationBound] = []
            if hitLimit || choicesLeftOut { bounds.append(.maxStates(options.maxStates)) }
            if let maxD = options.maxDepth, !depthCutNodes.isEmpty || depthCutSteps { bounds.append(.maxDepth(maxD)) }
            if inFlightCapHit { bounds.append(.maxInFlightWork(options.maxInFlightWork)) }
            if streamCapHit { bounds.append(.maxStreamEmissions(options.maxStreamEmissions)) }
            if externalCancellationSkipped { bounds.append(.externalCancellationsExcluded) }
            if options.workOutcomesSliced || workOutcomesSlicedAtRuntime { bounds.append(.workOutcomesSliced) }
            if dynamicOutcomesAssumed { bounds.append(.dynamicWorkOutcomesAssumed) }
            return bounds
        }

        look(at: initSnap.state, id: initId)

        // By intent, not by label: two intents can have the same label. And by text, because intents that differ only
        // in ignored values are equal.
        var userHits: [IntentText: Int] = [:]
        var userEnabled: Set<IntentText> = []
        var workHits: [String: Int] = [:]
        var cancelHits: [String: Int] = [:]
        var dynamicRuleEffective: [Int: Bool] = [:]
        if let rules = actionRules {
            for (ruleIdx, rule) in rules.enumerated() {
                for declared in rule.declaredIntents {
                    userHits[IntentText(declared)] = 0
                }
                if rule.declaredIntents.isEmpty {
                    dynamicRuleEffective[ruleIdx] = false
                }
            }
        }

        func makeCoverage() -> StateMachineCoverage {
            let labels = distinctLabels(userHits.keys)
            return StateMachineCoverage(
                userIntents: userHits.map { ActionCoverageEntry(action: labels[$0.key] ?? "", hitCount: $0.value) }
                    .sorted { $0.action < $1.action },
                workOutcomes: workHits.keys.sorted()
                    .map { ActionCoverageEntry(action: $0, hitCount: workHits[$0] ?? 0) },
                cancellations: cancelHits.keys.sorted().map { key in
                    ActionCoverageEntry(action: key, hitCount: cancelHits[key] ?? 0)
                },
                totalTransitions: transitionsExplored,
                noEffectUserIntents: userEnabled.filter { userHits[$0] == 0 }.compactMap { labels[$0] }.sorted(),
                vacuousDynamicRules: dynamicRuleEffective.filter { !$0.value }.keys.sorted()
                    .map { "dynamic allowIntents rule #\($0 + 1)" }
            )
        }

        func unverifiedResult(_ work: M.Work, _ steps: [VerificationStep<M>]) -> VerificationResult<M> {
            let message =
                "Unverified dynamic work '\(work)' has no declared outcomes — "
                    + "declare finite outcomes on AsyncWork, or provide sliceWork / ignoreWork in this proof."
            return VerificationResult(
                machineName: name,
                passed: false,
                counterexample: VerificationTrace(kind: .invariant, propertyName: message, steps: steps),
                statistics: stats(transitions: transitionsExplored, maxDepth: maxDepthReached, hitLimit: hitLimit),
                coverage: makeCoverage(),
                boundsHit: boundsReached(),
                livenessChecked: liveness.isEmpty
            )
        }

        while options.strategy == .bfs ? head < frontier.count : !frontier.isEmpty {
            let curId: Int
            if options.strategy == .bfs {
                curId = frontier[head]; head += 1
            } else {
                curId = frontier.removeLast()
            }
            if curId < 0 {
                guard let start = merged.removeValue(forKey: curId) else { continue }
                let expansion = enumerateTransitions(from: start.state)
                if expansion.droppedByInFlightCap { inFlightCapHit = true }
                if expansion.choicesLeftOut { choicesLeftOut = true }
                if let maxD = options.maxDepth, start.depth >= maxD {
                    // Without steps there is nothing that was not checked.
                    if expansion.transitions.isEmpty, let id = snapshotToId[start.state.key],
                       let index = indexOfMerged(start.state.state, into: id) {
                        mergedDepths[id]?[index].depth = 0
                    }
                    continue
                }
                if let (after, index) = brokenStep(from: start.state, expansion.transitions) {
                    let steps = trace(to: start.from, then: start.event, start.state)
                    return VerificationResult(
                        machineName: name,
                        passed: false,
                        counterexample: VerificationTrace(
                            kind: .transition, propertyName: transitionInvariants[index].name,
                            steps: steps + [step(steps.count, after.event, after.next)]
                        ),
                        statistics: stats(
                            transitions: transitionsExplored, maxDepth: max(maxDepthReached, start.depth + 1),
                            hitLimit: false
                        ),
                        coverage: makeCoverage(),
                        boundsHit: boundsReached(),
                        livenessChecked: liveness.isEmpty
                    )
                }
                if expansion.choicesLeftOut {
                    hitLimit = true
                    break
                }
                continue
            }
            // A node can be queued more than once (DFS depth relaxation); stale entries are skipped.
            guard queued[curId] else { continue }
            queued[curId] = false

            let curDepth = depth[curId]
            if curDepth > maxDepthReached { maxDepthReached = curDepth }

            let curSnap = snapshots[curId]
            let expansion = enumerateTransitions(from: curSnap)

            // Before the depth limit: a state at the limit is not followed further, but what is already known about it
            // counts, such as that nothing can happen in it.
            let firstLook = examined.insert(curId).inserted
            if firstLook {
                if expansion.droppedByInFlightCap { inFlightCapHit = true }
                if expansion.choicesLeftOut { choicesLeftOut = true }
                if expansion.streamCapReached { streamCapHit = true }
                if expansion.skippedExternalCancellation { externalCancellationSkipped = true }
                if expansion.assumedDynamicOutcomes { dynamicOutcomesAssumed = true }
                if expansion.workOutcomesSliced { workOutcomesSlicedAtRuntime = true }
                if let unverified = expansion.unverifiedWork {
                    return unverifiedResult(unverified, trace(to: curId))
                }
            }

            // A state whose only remaining behaviour was cut by a bound is not a real deadlock.
            if firstLook, expansion.transitions.isEmpty, options.checkDeadlock,
               !expansion.droppedByInFlightCap, !expansion.streamCapReached {
                return VerificationResult(
                    machineName: name,
                    passed: false,
                    counterexample: VerificationTrace(
                        kind: .deadlock, propertyName: "Deadlock", steps: trace(to: curId)
                    ),
                    statistics: stats(transitions: transitionsExplored, maxDepth: maxDepthReached, hitLimit: false),
                    coverage: makeCoverage(),
                    boundsHit: boundsReached(),
                    livenessChecked: liveness.isEmpty
                )
            }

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
                        let effective = nextSnap.key.proofKey != curSnap.key.proofKey
                            || nextSnap.state != curSnap.state
                            || nextSnap.entries != curSnap.entries || transition.startsWork
                            || (holdsIgnored(curId)
                                && PresentationDiff.proofIgnoredDiffers(curSnap.state, nextSnap.state))
                        let intent = IntentText(intent)
                        userEnabled.insert(intent)
                        userHits[intent, default: 0] += effective ? 1 : 0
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
                            coverage: makeCoverage(),
                            boundsHit: boundsReached(),
                            livenessChecked: liveness.isEmpty
                        )
                    }
                }

                if snapshotToId[nextSnap.key] == nil, snapshots.count >= options.maxStates {
                    look(at: nextSnap.state, id: nil)
                    hitLimit = true
                    if let unverified = nextSnap.entries.distinctEntries.map(\.work).first(where: isUnverified) {
                        return unverifiedResult(unverified, trace(to: curId, then: event, nextSnap))
                    }
                    break
                }
                let (nextId, inserted) = intern(nextSnap, d: curDepth + 1, p: (curId, event))
                if inserted { look(at: nextSnap.state, id: nextId) }
                let isMerged = !inserted &&
                    (firstExpansion || (options.maxDepth != nil && !transitionInvariants.isEmpty))
                    && mayDiffer(nextSnap, from: nextId)
                if isMerged, firstExpansion {
                    look(at: nextSnap.state, id: nextId)
                    let known = views[nextId] ?? view(of: snapshots[nextId])
                    views[nextId] = known
                    if let difference = difference(between: known, and: view(of: nextSnap)) {
                        return VerificationResult(
                            machineName: name,
                            passed: false,
                            counterexample: VerificationTrace(
                                kind: .invariant,
                                propertyName: "Two states with the same ProofKey are not the same to this proof: \(difference). "
                                    +
                                    "Only the first of them is followed, so include what this depends on in the ProofKey.",
                                steps: trace(to: curId) + [step(depth[curId] + 1, event, nextSnap)]
                            ),
                            statistics: stats(
                                transitions: transitionsExplored, maxDepth: maxDepthReached, hitLimit: false
                            ),
                            coverage: makeCoverage(),
                            boundsHit: boundsReached()
                        )
                    }
                }
                if isMerged, !transitionInvariants.isEmpty,
                   isToCheck(nextSnap.state, mergedInto: nextId, depth: curDepth + 1) {
                    mergedCount += 1
                    merged[-mergedCount] = MergedState(
                        from: curId, event: event, state: nextSnap, depth: curDepth + 1
                    )
                    frontier.append(-mergedCount)
                }
                if firstExpansion, needEdges {
                    edges[curId].append(
                        Edge(
                            event: event,
                            isTerminal: transition.isTerminal,
                            fullyCancelledWork: transition.fullyCancelledWork,
                            moves: transition.moves,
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
            if expansion.choicesLeftOut { hitLimit = true }
            if hitLimit { break }
        }

        // The search ended at `maxStates`. What the states already found say about work that cannot be checked counts.
        if hitLimit {
            for id in snapshots.indices where !examined.contains(id) {
                if let unverified = snapshots[id].entries.distinctEntries.map(\.work).first(where: isUnverified) {
                    return unverifiedResult(unverified, trace(to: id))
                }
            }
        }

        let boundsHit = boundsReached()
        let truncated = boundsHit.contains(where: \.truncatesProof)
        let livenessChecked = liveness.isEmpty || (options.checkLiveness && !truncated)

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
                        boundsHit: boundsHit,
                        livenessChecked: true,
                        projectedStatesMerged: projectedStatesMerged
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
        for (index, req) in reachability.enumerated() where witnesses[index] == nil {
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

    /// The first of the steps out of `snapshot` that breaks a step rule, if any, and the rule.
    private func brokenStep(from snapshot: Snapshot, _ steps: [Transition]) -> (Transition, Int)? {
        for transition in steps {
            if let index = transitionInvariants
                .firstIndex(where: { !$0.check(snapshot.state, transition.event, transition.next.state) }) {
                return (transition, index)
            }
        }
        return nil
    }

    /// What the proof itself asks about a state, apart from the rules that are checked on every state found.
    private struct ProofView {
        /// The intents that each `allow` rule gives, or `userIntents(in:)` without such rules. None for a rule that
        /// has been used as often as it may be: what it depends on no longer matters.
        var intents: [Set<M.Intent>]
        /// Whether the conditions of each liveness rule hold.
        var liveness: [[Bool]]
    }

    private func view(of snapshot: Snapshot) -> ProofView {
        let state = snapshot.state
        return ProofView(
            intents: actionRules.map { rules in
                zip(rules, snapshot.actionCounts).map { rule, used in
                    if let most = rule.maxTimes, used >= most { return [] }
                    return rule.condition?(state) == false ? [] : Set(rule.intents(state))
                }
            } ?? [Set(machine.userIntents(in: state))],
            liveness: !options.checkLiveness ? [] : liveness.map { rule in
                switch rule {
                case .eventually(_, let condition), .alwaysEventually(_, let condition): [condition(state)]
                case .leadsTo(_, let from, let to): [from(state), to(state)]
                }
            }
        )
    }

    private func difference(between first: ProofView, and second: ProofView) -> String? {
        /// Which of the rules without a budget allows an intent makes no difference.
        func unlimited(_ view: ProofView) -> Set<M.Intent> {
            zip(view.intents, actionRules ?? []).reduce(into: []) { if $1.1.maxTimes == nil { $0.formUnion($1.0) } }
        }
        // Coverage counts intents by their text, too.
        func isSame(_ first: Set<M.Intent>, _ second: Set<M.Intent>) -> Bool {
            first == second
                && (!options.requireFullCoverage || Set(first.map(IntentText.init)) == Set(second.map(IntentText.init)))
        }
        let sameUnlimited = actionRules != nil && isSame(unlimited(first), unlimited(second))
        // But whether a rule without a list of intents ever does something is a question of its own.
        func isCounted(_ rule: ProofPlan<M>.ActionRule) -> Bool {
            options.requireFullCoverage && rule.declaredIntents.isEmpty
        }
        if let index = first.intents.indices.first(where: { index in
            first.intents[index] != second.intents[index]
                && !(sameUnlimited && actionRules.map { $0[index].maxTimes == nil && !isCounted($0[index]) } == true)
        }) {
            return actionRules == nil
                ? "userIntents(in:) allows other intents" : "allow rule #\(index + 1) allows other intents"
        }
        if let index = first.liveness.indices.first(where: { first.liveness[$0] != second.liveness[$0] }) {
            return "the liveness rule \"\(liveness[index].name)\" has another answer"
        }
        return nil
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

    /// A label for each intent. The short ones, except where several intents would share one.
    private func distinctLabels(_ intents: some Collection<IntentText>) -> [IntentText: String] {
        var out: [IntentText: String] = [:]
        var taken: Set<String> = []
        let groups = Dictionary(grouping: intents, by: { cleanLabel($0.intent) })
        // First those that keep their label, so that no number added to another gives the same one.
        for (short, same) in groups where same.count == 1 {
            taken.insert(short)
            out[same[0]] = short
        }
        let shared = groups.values.filter { $0.count > 1 }.joined().map { (intent: $0, full: $0.text) }
        for (intent, full) in shared.sorted(by: { $0.full < $1.full }) {
            var label = full
            var number = 2
            while !taken.insert(label).inserted {
                label = "\(full) (\(number))"
                number += 1
            }
            out[intent] = label
        }
        return out
    }

    private func shouldCancelByGroup(existing: M.Work, spawned: [M.Work]) -> Bool {
        guard let group = machine.workMetadata(for: existing).cancelGroup else { return false }
        return spawned.contains { newFx in
            let metadata = machine.workMetadata(for: newFx)
            return metadata.cancelsPreviousInGroup && metadata.cancelGroup == group
        }
    }

    /// Whether nothing says what `work` can deliver: not the machine, and not the proof.
    private func isUnverified(_ work: M.Work) -> Bool {
        let metadata = machine.workMetadata(for: work)
        return metadata.hasUnverifiedOutcomes && hasOutcomeOverride?(work) != true
            && !(metadata.isStreaming && hasTerminalOverride?(work) == true)
    }

    /// Whether `work` is a stream without an end, whose handler can return at any time.
    private func canReturn(_ work: M.Work) -> Bool {
        machine.workMetadata(for: work).isStreaming && machine.terminalOutcomes(of: work).isEmpty
            && (terminalOutcomeOverride?(work) ?? []).isEmpty
    }

    /// How many choices one step can have. With more, the search counts as cut off.
    private var mostChoices: Int {
        min(max(options.maxStates, 1000), 1_000_000)
    }

    private func enumerateTransitions(from snap: Snapshot) -> Expansion {
        var result = Expansion()

        func emit(
            _ event: Event,
            state: M.State,
            entries: InFlightBag,
            actionCounts: [Int]? = nil,
            pending: [M.Intent] = [],
            ruleIndex: Int? = nil,
            isTerminal: Bool = false,
            fullyCancelledWork: Set<M.Work> = [],
            moves: Moves = [:],
            startsWork: Bool = false
        ) {
            guard entries.total <= options.maxInFlightWork else {
                result.droppedByInFlightCap = true
                return
            }
            result.transitions.append(
                Transition(
                    event: event,
                    next: Snapshot(
                        state: state,
                        key: SnapshotKey(
                            proofKey: machine.proofKey(for: state),
                            entries: entries,
                            actionCounts: actionCounts ?? snap.actionCounts,
                            pendingCancellations: pending
                        )
                    ),
                    ruleIndex: ruleIndex,
                    isTerminal: isTerminal,
                    fullyCancelledWork: fullyCancelledWork,
                    moves: moves,
                    startsWork: startsWork
                )
            )
        }

        // What a task that was cancelled still is, if its result was on its way: one delivery, within
        // `maxStreamEmissions`. `nil` when it has nothing to deliver.
        func late(_ entry: InFlightEntry) -> InFlightEntry? {
            let work = entry.work
            let isStream = machine.workMetadata(for: work).isStreaming
            let outcomes = outcomeOverride?(work) ?? machine.outcomes(of: work)
            let terminals = isStream ? terminalOutcomeOverride?(work) ?? machine.terminalOutcomes(of: work) : []
            let isSpent = isStream && entry.member.emitted >= options.maxStreamEmissions
            guard isUnverified(work) || !terminals.isEmpty || (!isSpent && !outcomes.isEmpty) else { return nil }
            let member = DispatchMember(work: work, emitted: isSpent ? options.maxStreamEmissions : 0)
            return InFlightEntry(member: member, originIntent: nil, phase: .late)
        }

        // The choices, other than none, among `elements`.
        func choices<Element>(of elements: [Element]) -> [[Element]] {
            var out: [[Element]] = [[]]
            fill: for element in elements {
                for choice in out {
                    guard out.count < mostChoices else {
                        result.choicesLeftOut = true
                        break fill
                    }
                    out.append(choice + [element])
                }
            }
            return Array(out.dropFirst())
        }

        // The change with every choice of the results that still arrive from the tasks it cancelled. Only none without
        // `allowCancelRaces`.
        func settled(_ change: InFlightChange) -> [InFlightChange] {
            var choices: [[InFlightEntry: Int]] = [[:]]
            fill: for (entry, count) in options.allowCancelRaces ? change.lateCandidates(late) : [:] {
                for choice in choices {
                    for copies in 1...count {
                        guard choices.count < mostChoices else {
                            result.choicesLeftOut = true
                            break fill
                        }
                        choices.append(choice.merging([entry: copies]) { $1 })
                    }
                }
            }
            return choices.map { change.settled($0, late) }
        }

        // Whether tasks that one dispatch of `intent` starts can be cancelled together from outside.
        func isCancellable(_ intent: M.Intent) -> Bool {
            options.exploreSilentCancellation || isNotified(intent)
        }

        // Whether cancelling what `intent` started from outside sends an intent.
        func isNotified(_ intent: M.Intent) -> Bool {
            options.exploreExternalCancellations && machine.cancellationIntent(for: intent) != nil
        }

        // What one `cancel(where:)` shows of an origin: the intent that it sends, and to step rules the origin itself.
        func sign(of intent: M.Intent) -> M.Intent? {
            guard options.exploreExternalCancellations, let sent = machine.cancellationIntent(for: intent) else {
                return nil
            }
            return transitionInvariants.contains(where: \.readsEvent) ? intent : sent
        }

        // Applies `intent` and its cooperative cancellation, adds the work it starts, and emits the transition, with
        // a raced variant for every choice of late results when `allowCancelRaces` is on.
        //
        // `change` has what happened to the work before: the task that this very event ends, or a cancellation from
        // outside.
        func emitDispatch(
            _ event: Event,
            intent: M.Intent,
            change: InFlightChange,
            actionCounts: [Int]? = nil,
            pending: [M.Intent] = [],
            ruleIndex: Int? = nil,
            isTerminal: Bool = false
        ) {
            var nextState = snap.state
            var change = change
            let spawned = machine.reduce(&nextState, intent: intent)
            // Work that already lost a cancel race is no longer registered, so it cannot be cancelled again.
            change.cancel { entry in
                machine.shouldCancel(entry.work, on: intent, state: nextState)
                    || shouldCancelByGroup(existing: entry.work, spawned: spawned)
            }
            // A work value whose every prior in-flight instance was cancelled cannot be considered starved
            // even if `spawned` immediately launches a fresh instance of the same work value.
            let fullyCancelled = change.fullyCancelledWork
            // Nothing asks where work came from when no cancellation from outside can tell.
            let hasOrigin = options.exploreSilentCancellation || machine.cancellationIntent(for: intent) != nil
            change.start(
                spawned, from: hasOrigin ? intent : nil, cancelledTogether: spawned.count > 1 && isCancellable(intent)
            )
            // Non-cooperative races: any of the cancelled tasks may already have produced its result, which is still
            // delivered, once, after the cancellation.
            for change in settled(change) {
                var change = change
                change.renumber(sign)
                emit(
                    event, state: nextState, entries: change.bag, actionCounts: actionCounts, pending: pending,
                    ruleIndex: ruleIndex, isTerminal: isTerminal, fullyCancelledWork: fullyCancelled,
                    moves: change.moves, startsWork: !spawned.isEmpty
                )
            }
        }

        // A step that changes only the work in flight.
        func emitSilent(_ event: Event, change: InFlightChange, isTerminal: Bool = false) {
            for settled in settled(change) {
                var settled = settled
                settled.renumber(sign)
                emit(
                    event, state: snap.state, entries: settled.bag, isTerminal: isTerminal,
                    fullyCancelledWork: change.fullyCancelledWork, moves: settled.moves
                )
            }
        }

        // The work in flight, before anything happens to it.
        let unchanged = InFlightChange(snap.entries, tracksTasks: options.checkLiveness && !liveness.isEmpty)

        func ending(_ entry: InFlightEntry, as member: DispatchMember? = nil) -> InFlightChange {
            var change = unchanged
            change.replace(entry, with: member)
            return change
        }

        func cancelling(_ origins: some Collection<M.Intent>) -> InFlightChange {
            let origins = Set(origins)
            var change = unchanged
            change.cancel { $0.originIntent.map(origins.contains) == true }
            return change
        }

        // What cancelling work of `origin` can do: end one dispatch, through its `IntentHandle`, or all of them, with
        // `ViewModel.cancel(_:)`. Cancelling several handles is several steps.
        func cancellations(of origin: M.Intent) -> [InFlightChange] {
            var out = [cancelling([origin])]
            var seen = Set(out.map(\.bag))
            for entry in snap.entries.distinctEntries where entry.phase == .running && entry.originIntent == origin {
                var change = unchanged
                change.cancelDispatch(of: entry)
                if seen.insert(change.bag).inserted { out.append(change) }
            }
            return out
        }

        // 0. The rest of a `cancel(where:)`: the runtime sends the cancellation intents in one turn.
        if let origin = snap.pendingCancellations.first {
            if let cancelIntent = machine.cancellationIntent(for: origin) {
                emitDispatch(
                    .cancelled(origin, delivered: cancelIntent), intent: cancelIntent, change: unchanged,
                    pending: Array(snap.pendingCancellations.dropFirst())
                )
            }
            return result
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
                        .user(intent), intent: intent, change: unchanged, actionCounts: nextCounts, ruleIndex: ruleIdx
                    )
                }
            }
        } else {
            for intent in machine.userIntents(in: snap.state) {
                emitDispatch(.user(intent), intent: intent, change: unchanged)
            }
        }

        // 2. External cancellation of in-flight intents (when `cancellationIntent(for:)` is defined): one dispatch
        //    (`handle.cancel()`), every dispatch of an intent (`cancel(_:)`), or several intents (`cancel(where:)`).
        let origins = snap.entries.originIntents
        let cancellable = origins.filter { machine.cancellationIntent(for: $0) != nil }
        let silent = origins.filter { machine.cancellationIntent(for: $0) == nil }
        if options.exploreExternalCancellations {
            for origin in cancellable {
                guard let cancelIntent = machine.cancellationIntent(for: origin) else { continue }
                for change in cancellations(of: origin) {
                    emitDispatch(.cancelled(origin, delivered: cancelIntent), intent: cancelIntent, change: change)
                }
            }
            // The choices keep the order of launch, which is the order of the intents.
            for chosen in choices(of: cancellable) where chosen.count > 1 {
                guard let first = chosen.first,
                      let cancelIntent = machine.cancellationIntent(for: first) else { continue }
                emitDispatch(
                    .cancelled(first, delivered: cancelIntent), intent: cancelIntent,
                    change: cancelling(chosen), pending: Array(chosen.dropFirst())
                )
            }
        } else if !cancellable.isEmpty {
            result.skippedExternalCancellation = true
        }

        // 2b. Cancellation that delivers no intent: `cancel(_:)` / `handle.cancel()` for an origin without
        //     a cancellation intent, and `cancelAllWork()`. The work simply disappears; state is
        //     untouched.
        if options.exploreSilentCancellation, !origins.isEmpty {
            for origin in silent {
                for change in cancellations(of: origin) {
                    emitSilent(.workDropped(origin: origin), change: change)
                }
            }
            var change = unchanged
            change.cancel { _ in true }
            emitSilent(.workDropped(origin: nil), change: change)
        }

        // Streams whose end can change the order of cancellation intents: the first that an intent has running, if all
        // of those are streams that can just return, and if it has later ones. They return in one order, because no
        // other order gives anything else.
        var nextInFront: Set<InFlightEntry> = []
        for (_, entries) in Dictionary(grouping: snap.entries.counts.keys, by: \.originIntent) {
            let running = entries.filter { $0.phase == .running && $0.originIntent != nil }
            guard let first = running.map(\.place).min(),
                  running.contains(where: { $0.place > first }) else { continue }
            let front = running.filter { $0.place == first }
            guard front.allSatisfy({ canReturn($0.work) }) else { continue }
            if let next = front.min(by: { "\($0)" < "\($1)" }) { nextInFront.insert(next) }
        }

        // 3. Any in-flight async effect completing (or streaming work emitting / finishing) in ANY order
        for entry in snap.entries.distinctEntries {
            let metadata = machine.workMetadata(for: entry.work)
            if metadata.hasUnverifiedOutcomes {
                guard !isUnverified(entry.work) else {
                    result.unverifiedWork = entry.work
                    return result
                }
                result.assumedDynamicOutcomes = true
            }
            // A late result after cancellation is a single delivery, even for a stream.
            let isStream = metadata.isStreaming && !entry.isLate
            let isSpent = metadata.isStreaming && entry.member.emitted >= options.maxStreamEmissions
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
                if terminalOutcomeOverride != nil, metadata.isStreaming, !declaredTerminals.isEmpty {
                    let effective = Set(terminalIntents)
                    if declaredTerminals.contains(where: { !effective.contains($0) }) {
                        result.workOutcomesSliced = true
                    }
                }
            }
            if isStream {
                // The handler of a stream without an end can still end it: with a last delivery, or by returning.
                let canEnd = declaredTerminals.isEmpty && terminalIntents.isEmpty
                if isSpent {
                    if !outcomeIntents.isEmpty { result.streamCapReached = true }
                } else {
                    var emitted = entry.member
                    emitted.emitted += 1
                    for outcomeIntent in outcomeIntents {
                        emitDispatch(
                            .workCompleted(entry.work, delivered: outcomeIntent), intent: outcomeIntent,
                            change: ending(entry, as: emitted)
                        )
                    }
                }
                // Terminal outcomes of a finite stream remain enabled even after `maxStreamEmissions`,
                // and remove one instance of the stream from the in-flight bag.
                for terminalIntent in terminalIntents {
                    emitDispatch(
                        .workCompleted(entry.work, delivered: terminalIntent), intent: terminalIntent,
                        change: ending(entry), isTerminal: true
                    )
                }
                // When the handler returns, the runtime forgets the work without sending anything. That is mostly the
                // same as a stream that stays silent, but a deadlock can follow, and what the same intent started
                // later can then be the first of it that a `cancel(where:)` finds.
                let isInFront = nextInFront.contains(entry)
                if canEnd, options.checkDeadlock || isInFront {
                    emitSilent(.workFinished(entry.work), change: ending(entry))
                }
            } else {
                // Non-streaming work OR a cancel-raced late delivery (for a stream: either a mid-stream emission, if
                // it had any left, or a terminal outcome, once before disappearing).
                let allSingleShot = metadata.isStreaming
                    ? (isSpent ? [] : outcomeIntents) + terminalIntents : outcomeIntents
                if allSingleShot.isEmpty {
                    // Fire-and-forget work: the runtime deregisters it when it finishes, with no dispatch.
                    emitSilent(.workFinished(entry.work), change: ending(entry), isTerminal: true)
                }
                for outcomeIntent in allSingleShot {
                    emitDispatch(
                        .workCompleted(entry.work, delivered: outcomeIntent), intent: outcomeIntent,
                        change: ending(entry), isTerminal: true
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
        //    Not in the middle of a `cancel(where:)`, whose intents all follow in the same turn.
        let stuttering = Set(allowed.filter { u in
            snapshots[u].pendingCancellations.isEmpty && !edges[u].contains(where: { isFairCompletion($0) != nil })
        })
        if let witness = validPrefix(to: stuttering) {
            return VerificationTrace(
                kind: .liveness,
                propertyName: prop.name,
                steps: witness.steps,
                loopStartIndex: witness.steps.count - 1
            )
        }

        // 2. A cycle inside `allowed` on which every task that can end does end: it finishes, or it is cancelled. Work
        //    that has no completion step in the model (unbounded streams) may stay forever.
        for component in fairComponents(within: allowed, snapshots: snapshots, edges: edges) {
            guard let witness = validPrefix(to: component) else { continue }
            var steps = witness.steps
            let loopStart = steps.count - 1
            for edge in fairLoop(from: witness.anchor, within: component, snapshots: snapshots, edges: edges) {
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

    /// The tasks of `snapshot` that are assumed to end: all but streams without an end.
    func endingTasks(of snapshot: Snapshot) -> [InFlightEntry: Int] {
        snapshot.entries.counts.filter { entry, _ in
            entry.isLate || !machine.workMetadata(for: entry.work).isStreaming
                || !(terminalOutcomeOverride?(entry.work) ?? machine.terminalOutcomes(of: entry.work)).isEmpty
        }
    }

    /// Parts of `nodes` in which the app can go around forever while each task that can end does end.
    ///
    /// A state with a task that cannot end inside a component can be visited only a limited number of times, so it is
    /// left out, and what remains is looked at again.
    private func fairComponents(within nodes: Set<Int>, snapshots: [Snapshot], edges: [[Edge]]) -> [Set<Int>] {
        var fair: [Set<Int>] = []
        var waiting = [nodes]
        while let nodes = waiting.popLast() {
            for component in tarjan(nodes: nodes, edges: edges) {
                guard component.count > 1 || component.contains(where: { node in
                    edges[node].contains { $0.target == node }
                }) else { continue }
                let next = stepsToEnd(within: component, snapshots: snapshots, edges: edges)
                let left = component.filter { node in
                    endingTasks(of: snapshots[node]).keys.allSatisfy { next[RunningTask(node: node, entry: $0)] != nil }
                }
                if left.count == component.count {
                    fair.append(component)
                } else if !left.isEmpty {
                    waiting.append(left)
                }
            }
        }
        return fair
    }

    /// A task in one of the states.
    private struct RunningTask: Hashable {
        let node: Int
        let entry: InFlightEntry
    }

    /// For each task that can end inside `component`, the first step of a shortest way there, and what the task is
    /// after it: `nil` when that step ends it.
    private func stepsToEnd(
        within component: Set<Int>, snapshots: [Snapshot], edges: [[Edge]]
    ) -> [RunningTask: (edge: Edge, entry: InFlightEntry?)] {
        var next: [RunningTask: (edge: Edge, entry: InFlightEntry?)] = [:]
        var before: [RunningTask: [(task: RunningTask, edge: Edge)]] = [:]
        var queue: [RunningTask] = []
        for node in component.sorted() {
            for entry in endingTasks(of: snapshots[node]).keys {
                let task = RunningTask(node: node, entry: entry)
                for edge in edges[node] where component.contains(edge.target) {
                    for after in edge.moves[entry] ?? [entry] {
                        if let after {
                            before[RunningTask(node: edge.target, entry: after), default: []].append((task, edge))
                        } else if next[task] == nil {
                            next[task] = (edge, nil)
                            queue.append(task)
                        }
                    }
                }
            }
        }
        var head = 0
        while head < queue.count {
            let task = queue[head]
            head += 1
            for (earlier, edge) in before[task] ?? [] where next[earlier] == nil {
                next[earlier] = (edge, task.entry)
                queue.append(earlier)
            }
        }
        return next
    }

    /// A closed walk from `anchor` on which every task that runs at its start ends, so that the printed loop is itself
    /// a fair execution.
    private func fairLoop(
        from anchor: Int,
        within component: Set<Int>,
        snapshots: [Snapshot],
        edges: [[Edge]]
    ) -> [Edge] {
        let next = stepsToEnd(within: component, snapshots: snapshots, edges: edges)
        var walk: [Edge] = []
        var node = anchor
        var tasks = endingTasks(of: snapshots[anchor]).sorted { "\($0.key)" < "\($1.key)" }
            .flatMap { Array(repeating: $0.key, count: $0.value) }

        // Takes `edge`, on which `first` becomes `after`, and says what the other tasks become.
        func take(_ edge: Edge, first: InFlightEntry?, after: InFlightEntry?) {
            var ended: Set<InFlightEntry> = []
            if let first, after == nil { ended.insert(first) }
            tasks = tasks.compactMap { entry in
                let moves = edge.moves[entry] ?? [entry]
                guard moves.contains(nil), moves.count == 1 || ended.insert(entry).inserted else {
                    return moves.compactMap(\.self).min { "\($0)" < "\($1)" }
                }
                return nil
            }
            walk.append(edge)
            node = edge.target
        }

        while var first = tasks.first {
            tasks.removeFirst()
            var isRunning = true
            while isRunning, let step = next[RunningTask(node: node, entry: first)] {
                take(step.edge, first: first, after: step.entry)
                if let entry = step.entry { first = entry } else { isRunning = false }
            }
        }
        if walk.isEmpty, let edge = edges[anchor].first(where: { component.contains($0.target) }) {
            take(edge, first: nil, after: nil)
        }
        return walk + path(from: node, to: anchor, within: component, edges: edges)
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
