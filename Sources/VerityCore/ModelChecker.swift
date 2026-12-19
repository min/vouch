import Foundation

public enum SearchStrategy: String, Sendable, Codable {
    case bfs
    case dfs
}

public struct ModelCheckOptions: Sendable {
    public var maxStates: Int
    public var maxDepth: Int?
    public var checkDeadlock: Bool
    public var checkLiveness: Bool
    public var strategy: SearchStrategy

    public init(
        maxStates: Int = 200_000,
        maxDepth: Int? = nil,
        checkDeadlock: Bool = true,
        checkLiveness: Bool = true,
        strategy: SearchStrategy = .bfs
    ) {
        self.maxStates = maxStates
        self.maxDepth = maxDepth
        self.checkDeadlock = checkDeadlock
        self.checkLiveness = checkLiveness
        self.strategy = strategy
    }
}

public struct TraceStep: Sendable, Equatable {
    public let stepIndex: Int
    public let action: String
    public let state: TLAState

    public init(stepIndex: Int, action: String, state: TLAState) {
        self.stepIndex = stepIndex
        self.action = action
        self.state = state
    }
}

public struct Counterexample: Sendable, Equatable {
    public let kind: ViolationKind
    public let propertyName: String
    public let steps: [TraceStep]
    /// For liveness (lasso) counterexamples, the 0-based index into `steps` where the cycle loops back.
    public let loopStartIndex: Int?

    public init(
        kind: ViolationKind,
        propertyName: String,
        steps: [TraceStep],
        loopStartIndex: Int? = nil
    ) {
        self.kind = kind
        self.propertyName = propertyName
        self.steps = steps
        self.loopStartIndex = loopStartIndex
    }
}

public enum ViolationKind: String, Sendable, Equatable, Codable {
    case invariant
    case transition
    case deadlock
    case liveness
    case reachability
    case coverage
}

public struct ModelCheckStatistics: Sendable, Equatable {
    public let distinctStates: Int
    public let transitionsExplored: Int
    public let maxDepthReached: Int
    public let durationSeconds: Double
    public let hitStateLimit: Bool

    public init(
        distinctStates: Int,
        transitionsExplored: Int,
        maxDepthReached: Int,
        durationSeconds: Double,
        hitStateLimit: Bool
    ) {
        self.distinctStates = distinctStates
        self.transitionsExplored = transitionsExplored
        self.maxDepthReached = maxDepthReached
        self.durationSeconds = durationSeconds
        self.hitStateLimit = hitStateLimit
    }
}

public struct ActionCoverageEntry: Sendable, Equatable {
    public let action: String
    public let hitCount: Int

    public init(action: String, hitCount: Int) {
        self.action = action
        self.hitCount = hitCount
    }
}

public struct CoverageReport: Sendable, Equatable {
    public let actions: [ActionCoverageEntry]
    public let totalTransitions: Int

    public init(actions: [ActionCoverageEntry], totalTransitions: Int) {
        self.actions = actions
        self.totalTransitions = totalTransitions
    }

    public var deadActions: [String] {
        actions.filter { $0.hitCount == 0 }.map(\.action)
    }

    public var coveredCount: Int {
        actions.count(where: { $0.hitCount > 0 })
    }

    public var coveragePercentage: Double {
        guard !actions.isEmpty else { return 100.0 }
        return (Double(coveredCount) / Double(actions.count)) * 100.0
    }
}

public struct ModelCheckResult: Sendable, Equatable {
    public let passed: Bool
    public let counterexample: Counterexample?
    public let statistics: ModelCheckStatistics
    public let coverage: CoverageReport

    public init(
        passed: Bool,
        counterexample: Counterexample?,
        statistics: ModelCheckStatistics,
        coverage: CoverageReport = CoverageReport(actions: [], totalTransitions: 0)
    ) {
        self.passed = passed
        self.counterexample = counterexample
        self.statistics = statistics
        self.coverage = coverage
    }
}

/// Resolved specification components extracted from `SPECIFICATION Spec` or explicit `INIT`/`NEXT`.
public struct ResolvedSpec: Sendable {
    public let initExpr: TLAExpr
    public let nextExpr: TLAExpr
    public let fairness: [FairnessConstraint]

    public init(initExpr: TLAExpr, nextExpr: TLAExpr, fairness: [FairnessConstraint] = []) {
        self.initExpr = initExpr
        self.nextExpr = nextExpr
        self.fairness = fairness
    }
}

public enum FairnessKind: Sendable, Equatable {
    case weak
    case strong
}

public struct FairnessConstraint: Sendable, Equatable {
    public let kind: FairnessKind
    public let vars: [String]
    public let action: TLAExpr

    public init(kind: FairnessKind, vars: [String], action: TLAExpr) {
        self.kind = kind
        self.vars = vars
        self.action = action
    }
}

/// Complete reachable state graph built during exploration (used for trace reconstruction and liveness SCC checks).
public struct StateGraph: Sendable {
    public var states: [TLAState] = []
    public var stateToId: [TLAState: Int] = [:]
    public var initialIds: [Int] = []
    public var edges: [[(action: String, target: Int)]] = []
    public var parent: [Int: (from: Int, action: String)] = [:]
    public var depth: [Int] = []

    public init() {}

    @discardableResult
    public mutating func intern(_ state: TLAState, depth d: Int, parent p: (from: Int, action: String)? = nil) -> (
        id: Int, inserted: Bool
    ) {
        if let existing = stateToId[state] {
            return (existing, false)
        }
        let id = states.count
        states.append(state)
        stateToId[state] = id
        edges.append([])
        depth.append(d)
        if let p {
            parent[id] = p
        }
        return (id, true)
    }

    public func reconstructTrace(to targetId: Int) -> [TraceStep] {
        var chain: [(action: String, stateId: Int)] = []
        var cur = targetId
        while let p = parent[cur] {
            chain.append((action: p.action, stateId: cur))
            cur = p.from
        }
        chain.append((action: "Init", stateId: cur))
        chain.reverse()
        return chain.enumerated().map { idx, item in
            TraceStep(stepIndex: idx, action: item.action, state: states[item.stateId])
        }
    }
}

/// Exhaustive BFS/DFS explicit-state model checker for TLA+ modules (native Swift TLC).
public struct TLAModelChecker: Sendable {
    public let module: TLAModule
    public let config: TLAConfig
    public let options: ModelCheckOptions

    public init(module: TLAModule, config: TLAConfig = TLAConfig(), options: ModelCheckOptions? = nil) {
        self.module = module
        self.config = config
        var opts = options ?? ModelCheckOptions()
        if !config.checkDeadlock {
            opts.checkDeadlock = false
        }
        self.options = opts
    }

    public func check() throws -> ModelCheckResult {
        let startTime = Date()
        let evaluator = try TLAEvaluator(module: module, config: config)
        let resolved = try resolveSpec(evaluator: evaluator)

        var graph = StateGraph()
        let initialStates = try evaluator.enumerateInitialStates(initExpr: resolved.initExpr)
        if initialStates.isEmpty {
            throw TLAEvalError("Init predicate produced zero initial states")
        }

        // Resolve invariant & constraint expressions
        let invariants: [(String, TLAExpr)] = try config.invariants.map { name in
            guard let def = module.definition(named: name) else {
                throw TLAEvalError("Invariant '\(name)' is not defined in module '\(module.name)'")
            }
            return (name, def.body)
        }
        let constraints: [TLAExpr] = try config.constraints.map { name in
            guard let def = module.definition(named: name) else {
                throw TLAEvalError("State constraint '\(name)' is not defined in module '\(module.name)'")
            }
            return def.body
        }

        var frontier: [Int] = []
        var frontierHead = 0

        for initState in initialStates {
            guard try satisfiesConstraints(initState, constraints: constraints, evaluator: evaluator) else {
                continue
            }
            let (id, inserted) = graph.intern(initState, depth: 0)
            if inserted {
                graph.initialIds.append(id)
                frontier.append(id)

                if let violated = try checkInvariants(initState, invariants: invariants, evaluator: evaluator) {
                    let trace = graph.reconstructTrace(to: id)
                    return ModelCheckResult(
                        passed: false,
                        counterexample: Counterexample(kind: .invariant, propertyName: violated, steps: trace),
                        statistics: makeStats(
                            graph: graph, transitions: 0, maxDepth: 0, start: startTime, hitLimit: false
                        )
                    )
                }
            }
        }

        var transitionsExplored = 0
        var maxDepthReached = 0
        var hitLimit = false
        let needFullGraph = options.checkLiveness && !config.properties.isEmpty
        var actionHits: [String: Int] = [:]
        // Seed known top-level action names from `Next` disjuncts so dead (0-hit) actions are detected
        for declared in extractDeclaredActionNames(from: resolved.nextExpr) {
            actionHits[declared] = 0
        }

        while options.strategy == .bfs ? frontierHead < frontier.count : !frontier.isEmpty {
            let currentId: Int
            if options.strategy == .bfs {
                currentId = frontier[frontierHead]
                frontierHead += 1
            } else {
                currentId = frontier.removeLast()
            }

            let curDepth = graph.depth[currentId]
            if curDepth > maxDepthReached { maxDepthReached = curDepth }
            if let limitDepth = options.maxDepth, curDepth >= limitDepth {
                continue
            }

            let currentState = graph.states[currentId]
            let transitions = try evaluator.enumerateTransitions(actionExpr: resolved.nextExpr, from: currentState)

            if transitions.isEmpty, options.checkDeadlock {
                let trace = graph.reconstructTrace(to: currentId)
                return ModelCheckResult(
                    passed: false,
                    counterexample: Counterexample(kind: .deadlock, propertyName: "Deadlock", steps: trace),
                    statistics: makeStats(
                        graph: graph, transitions: transitionsExplored, maxDepth: maxDepthReached, start: startTime,
                        hitLimit: false
                    ),
                    coverage: makeCoverage(actionHits: actionHits, totalTransitions: transitionsExplored)
                )
            }

            for t in transitions {
                guard try satisfiesConstraints(t.nextState, constraints: constraints, evaluator: evaluator) else {
                    continue
                }
                transitionsExplored += 1
                actionHits[t.action, default: 0] += 1
                // If a parameterized action like `Enter(1)` fired, also mark its base name `Enter` covered if seeded
                if let parenIdx = t.action.firstIndex(of: "(") {
                    let base = String(t.action[..<parenIdx])
                    if actionHits[base] != nil {
                        actionHits[base, default: 0] += 1
                    }
                }

                let (nextId, inserted) = graph.intern(
                    t.nextState, depth: curDepth + 1, parent: (from: currentId, action: t.action)
                )
                if needFullGraph {
                    graph.edges[currentId].append((action: t.action, target: nextId))
                }

                if inserted {
                    if let violated = try checkInvariants(t.nextState, invariants: invariants, evaluator: evaluator) {
                        let trace = graph.reconstructTrace(to: nextId)
                        return ModelCheckResult(
                            passed: false,
                            counterexample: Counterexample(kind: .invariant, propertyName: violated, steps: trace),
                            statistics: makeStats(
                                graph: graph, transitions: transitionsExplored,
                                maxDepth: max(maxDepthReached, curDepth + 1), start: startTime, hitLimit: false
                            ),
                            coverage: makeCoverage(actionHits: actionHits, totalTransitions: transitionsExplored)
                        )
                    }

                    if graph.states.count >= options.maxStates {
                        hitLimit = true
                        break
                    }
                    frontier.append(nextId)
                }
            }

            if hitLimit { break }
        }

        // Liveness & temporal property checking on the completed state graph
        if needFullGraph, !hitLimit {
            let livenessChecker = TLALivenessChecker(
                module: module,
                evaluator: evaluator,
                graph: graph,
                fairness: resolved.fairness
            )
            for propName in config.properties {
                guard let def = module.definition(named: propName) else {
                    throw TLAEvalError("Temporal property '\(propName)' is not defined in module '\(module.name)'")
                }
                if let ce = try livenessChecker.check(propertyName: propName, propertyExpr: def.body) {
                    return ModelCheckResult(
                        passed: false,
                        counterexample: ce,
                        statistics: makeStats(
                            graph: graph, transitions: transitionsExplored, maxDepth: maxDepthReached, start: startTime,
                            hitLimit: false
                        ),
                        coverage: makeCoverage(actionHits: actionHits, totalTransitions: transitionsExplored)
                    )
                }
            }
        }

        return ModelCheckResult(
            passed: true,
            counterexample: nil,
            statistics: makeStats(
                graph: graph, transitions: transitionsExplored, maxDepth: maxDepthReached, start: startTime,
                hitLimit: hitLimit
            ),
            coverage: makeCoverage(actionHits: actionHits, totalTransitions: transitionsExplored)
        )
    }

    private func satisfiesConstraints(
        _ state: TLAState,
        constraints: [TLAExpr],
        evaluator: TLAEvaluator
    ) throws -> Bool {
        guard !constraints.isEmpty else { return true }
        let e = evaluator.env(for: state)
        for c in constraints {
            if try !evaluator.evalBool(c, in: e) { return false }
        }
        return true
    }

    private func checkInvariants(_ state: TLAState, invariants: [(String, TLAExpr)], evaluator: TLAEvaluator) throws
        -> String? {
        guard !invariants.isEmpty else { return nil }
        let e = evaluator.env(for: state)
        for (name, expr) in invariants {
            if try !evaluator.evalBool(expr, in: e) {
                return name
            }
        }
        return nil
    }

    private func makeStats(
        graph: StateGraph,
        transitions: Int,
        maxDepth: Int,
        start: Date,
        hitLimit: Bool
    ) -> ModelCheckStatistics {
        ModelCheckStatistics(
            distinctStates: graph.states.count,
            transitionsExplored: transitions,
            maxDepthReached: maxDepth,
            durationSeconds: Date().timeIntervalSince(start),
            hitStateLimit: hitLimit
        )
    }

    private func makeCoverage(actionHits: [String: Int], totalTransitions: Int) -> CoverageReport {
        // Filter out parameterized base names that were only seeded when concrete instances like `Enter(1)` exist
        let hasParameterizedInstances = Set(
            actionHits.keys.compactMap { name -> String? in
                guard let idx = name.firstIndex(of: "(") else { return nil }
                return String(name[..<idx])
            }
        )
        let filtered = actionHits.filter { key, count in
            !(hasParameterizedInstances.contains(key) && count > 0)
        }
        let entries = filtered.keys.sorted().map { key in
            ActionCoverageEntry(action: key, hitCount: filtered[key] ?? 0)
        }
        return CoverageReport(actions: entries, totalTransitions: totalTransitions)
    }

    private func extractDeclaredActionNames(from expr: TLAExpr) -> [String] {
        switch expr {
        case .disj(let items):
            return items.flatMap { extractDeclaredActionNames(from: $0) }
        case .binary(.or, let l, let r):
            return extractDeclaredActionNames(from: l) + extractDeclaredActionNames(from: r)
        case .exists(_, let body):
            return extractDeclaredActionNames(from: body)
        case .identifier(let name):
            if name == "Next", let def = module.definition(named: name) {
                return extractDeclaredActionNames(from: def.body)
            }
            return [name]
        case .apply(.identifier(let name), _):
            return [name]
        default:
            return []
        }
    }

    // MARK: - Specification Resolution (`SPECIFICATION Spec` vs `INIT` / `NEXT`)

    private func resolveSpec(evaluator: TLAEvaluator) throws -> ResolvedSpec {
        if let specName = config.specification {
            guard let def = module.definition(named: specName) else {
                throw TLAEvalError("SPECIFICATION '\(specName)' is not defined in module '\(module.name)'")
            }
            return try decomposeSpecExpr(def.body, evaluator: evaluator)
        }

        let initName = config.initName ?? "Init"
        let nextName = config.nextName ?? "Next"

        // If neither explicit INIT nor NEXT was set, check for a default `Spec` definition first
        if config.initName == nil, config.nextName == nil, let specDef = module.definition(named: "Spec") {
            return try decomposeSpecExpr(specDef.body, evaluator: evaluator)
        }

        guard let initDef = module.definition(named: initName) else {
            throw TLAEvalError("Init definition '\(initName)' not found in module '\(module.name)'")
        }
        guard let nextDef = module.definition(named: nextName) else {
            throw TLAEvalError("Next definition '\(nextName)' not found in module '\(module.name)'")
        }
        return ResolvedSpec(initExpr: initDef.body, nextExpr: nextDef.body, fairness: [])
    }

    private func decomposeSpecExpr(_ expr: TLAExpr, evaluator: TLAEvaluator) throws -> ResolvedSpec {
        var conjuncts: [TLAExpr] = []
        flattenConj(expr, into: &conjuncts, evaluator: evaluator)

        var initExpr: TLAExpr?
        var nextExpr: TLAExpr?
        var fairness: [FairnessConstraint] = []

        for item in conjuncts {
            switch item {
            case .unary(.always, .stutterAction(let action, _)):
                nextExpr = action
            case .weakFairness(let vars, let action):
                fairness.append(
                    FairnessConstraint(
                        kind: .weak,
                        vars: evaluator.extractVarNames(from: vars),
                        action: action
                    )
                )
            case .strongFairness(let vars, let action):
                fairness.append(
                    FairnessConstraint(
                        kind: .strong,
                        vars: evaluator.extractVarNames(from: vars),
                        action: action
                    )
                )
            case .forall(let bounds, let body):
                let expanded = try expandQuantifiedFairness(bounds: bounds, body: body, evaluator: evaluator)
                fairness.append(contentsOf: expanded)
            default:
                if let existingInit = initExpr {
                    initExpr = .binary(.and, existingInit, item)
                } else {
                    initExpr = item
                }
            }
        }

        guard let resolvedInit = initExpr else {
            throw TLAEvalError("SPECIFICATION formula missing Init predicate")
        }
        guard let resolvedNext = nextExpr else {
            throw TLAEvalError("SPECIFICATION formula missing [][Next]_vars action")
        }
        return ResolvedSpec(initExpr: resolvedInit, nextExpr: resolvedNext, fairness: fairness)
    }

    private func flattenConj(_ expr: TLAExpr, into out: inout [TLAExpr], evaluator: TLAEvaluator) {
        switch expr {
        case .conj(let items):
            for i in items {
                flattenConj(i, into: &out, evaluator: evaluator)
            }
        case .binary(.and, let l, let r):
            flattenConj(l, into: &out, evaluator: evaluator)
            flattenConj(r, into: &out, evaluator: evaluator)
        case .identifier(let name):
            if let def = module.definition(named: name), def.params.isEmpty,
               containsTemporalOrFairness(def.body) {
                flattenConj(def.body, into: &out, evaluator: evaluator)
            } else {
                out.append(expr)
            }
        default:
            out.append(expr)
        }
    }

    private func containsTemporalOrFairness(_ expr: TLAExpr) -> Bool {
        switch expr {
        case .weakFairness, .strongFairness, .unary(.always, _), .unary(.eventually, _), .stutterAction:
            true
        case .conj(let items):
            items.contains(where: containsTemporalOrFairness)
        case .binary(.and, let l, let r):
            containsTemporalOrFairness(l) || containsTemporalOrFairness(r)
        case .forall(_, let body):
            containsTemporalOrFairness(body)
        default:
            false
        }
    }

    private func expandQuantifiedFairness(
        bounds: [TLAQuantifierBound],
        body: TLAExpr,
        evaluator: TLAEvaluator
    ) throws -> [FairnessConstraint] {
        var assignments: [[String: TLAValue]] = [[:]]
        for bound in bounds {
            for name in bound.names {
                var next: [[String: TLAValue]] = []
                for partial in assignments {
                    let dom = try evaluator.evalSet(bound.domain, in: evaluator.baseEnv.withLocals(partial))
                    for v in dom {
                        var copy = partial; copy[name] = v; next.append(copy)
                    }
                }
                assignments = next
            }
        }

        var result: [FairnessConstraint] = []
        for bind in assignments {
            let substituted = substituteLocals(body, bindings: bind)
            switch substituted {
            case .weakFairness(let vars, let action):
                result.append(
                    FairnessConstraint(kind: .weak, vars: evaluator.extractVarNames(from: vars), action: action)
                )
            case .strongFairness(let vars, let action):
                result.append(
                    FairnessConstraint(kind: .strong, vars: evaluator.extractVarNames(from: vars), action: action)
                )
            default:
                throw TLAEvalError("Quantified formula in SPECIFICATION must contain WF_ or SF_ fairness")
            }
        }
        return result
    }

    private func substituteLocals(_ expr: TLAExpr, bindings: [String: TLAValue]) -> TLAExpr {
        func valToExpr(_ v: TLAValue) -> TLAExpr {
            switch v {
            case .bool(let b): .bool(b)
            case .int(let i): .int(i)
            case .string(let s): .string(s)
            case .modelValue(let m): .identifier(m)
            case .set(let elems): .setLiteral(elems.map(valToExpr))
            case .sequence(let elems): .tuple(elems.map(valToExpr))
            case .function(let pairs):
                .recordLiteral(
                    pairs.compactMap { k, val -> TLARecordField? in
                        if case .string(let s) = k { return TLARecordField(s, valToExpr(val)) }
                        return nil
                    }
                )
            }
        }

        switch expr {
        case .identifier(let n):
            if let v = bindings[n] { return valToExpr(v) }
            return expr
        case .unary(let op, let e):
            return .unary(op, substituteLocals(e, bindings: bindings))
        case .binary(let op, let l, let r):
            return .binary(op, substituteLocals(l, bindings: bindings), substituteLocals(r, bindings: bindings))
        case .conj(let items):
            return .conj(items.map { substituteLocals($0, bindings: bindings) })
        case .disj(let items):
            return .disj(items.map { substituteLocals($0, bindings: bindings) })
        case .apply(let c, let args):
            return .apply(
                substituteLocals(c, bindings: bindings), args.map { substituteLocals($0, bindings: bindings) }
            )
        case .index(let b, let idxs):
            return .index(
                substituteLocals(b, bindings: bindings), idxs.map { substituteLocals($0, bindings: bindings) }
            )
        case .weakFairness(let v, let a):
            return .weakFairness(vars: v, action: substituteLocals(a, bindings: bindings))
        case .strongFairness(let v, let a):
            return .strongFairness(vars: v, action: substituteLocals(a, bindings: bindings))
        default:
            return expr
        }
    }
}
