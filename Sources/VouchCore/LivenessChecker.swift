import Foundation

/// Verifies TLA+ temporal/liveness properties (`[]P`, `<>P`, `P ~> Q`, `[]<>P`, `<>[]P`,
/// and bounded `\A` / `/\` combinations) over the reachable state graph under Weak (`WF`)
/// and Strong (`SF`) fairness constraints using Tarjan's SCC algorithm with lasso reconstruction.
public struct TLALivenessChecker: Sendable {
    public let module: TLAModule
    public let evaluator: TLAEvaluator
    public let graph: StateGraph
    public let fairness: [FairnessConstraint]

    public init(
        module: TLAModule,
        evaluator: TLAEvaluator,
        graph: StateGraph,
        fairness: [FairnessConstraint]
    ) {
        self.module = module
        self.evaluator = evaluator
        self.graph = graph
        self.fairness = fairness
    }

    /// Precomputed per-fairness-constraint enablement and transition-matching tables.
    private struct FairnessInfo {
        let constraint: FairnessConstraint
        /// States where `<<Action>>_vars` is enabled.
        let enabledStates: Set<Int>
        /// Pairs `(fromId, toId)` that constitute a `<<Action>>_vars` step.
        let matchingEdges: Set<EdgeKey>
    }

    private struct EdgeKey: Hashable {
        let from: Int
        let to: Int
    }

    private struct WitnessEdge {
        let from: Int
        let action: String
        let to: Int
    }

    public func check(propertyName: String, propertyExpr: TLAExpr) throws -> Counterexample? {
        let fairnessInfos = try precomputeFairness()
        return try checkFormula(
            propertyName: propertyName,
            expr: expandNamedTemporal(propertyExpr),
            env: evaluator.baseEnv,
            fairnessInfos: fairnessInfos
        )
    }

    // MARK: - Temporal Formula Dispatch

    private func expandNamedTemporal(_ expr: TLAExpr) -> TLAExpr {
        if case .identifier(let name) = expr, let def = module.definition(named: name), def.params.isEmpty {
            return expandNamedTemporal(def.body)
        }
        return expr
    }

    private func checkFormula(
        propertyName: String,
        expr: TLAExpr,
        env: TLAEnv,
        fairnessInfos: [FairnessInfo]
    ) throws -> Counterexample? {
        switch expr {
        case .conj(let items):
            for item in items {
                if let ce = try checkFormula(
                    propertyName: propertyName, expr: expandNamedTemporal(item), env: env, fairnessInfos: fairnessInfos
                ) {
                    return ce
                }
            }
            return nil

        case .binary(.and, let l, let r):
            if let ce = try checkFormula(
                propertyName: propertyName, expr: expandNamedTemporal(l), env: env, fairnessInfos: fairnessInfos
            ) {
                return ce
            }
            return try checkFormula(
                propertyName: propertyName, expr: expandNamedTemporal(r), env: env, fairnessInfos: fairnessInfos
            )

        case .forall(let bounds, let body):
            let assignments = try expandBounds(bounds, in: env)
            for bind in assignments {
                let subEnv = env.withLocals(bind)
                let label = bind.keys.sorted().compactMap { key in
                    bind[key].map { "\(key)=\($0)" }
                }.joined(separator: ",")
                if let ce = try checkFormula(
                    propertyName: "\(propertyName)[\(label)]",
                    expr: expandNamedTemporal(body),
                    env: subEnv,
                    fairnessInfos: fairnessInfos
                ) {
                    return ce
                }
            }
            return nil

        // []<>P  (infinitely often P)
        case .unary(.always, .unary(.eventually, let p)):
            return try checkAlwaysEventually(
                propertyName: propertyName, pred: p, env: env, fairnessInfos: fairnessInfos
            )

        // <>[]P  (eventually always P)
        case .unary(.eventually, .unary(.always, let p)):
            return try checkEventuallyAlways(
                propertyName: propertyName, pred: p, env: env, fairnessInfos: fairnessInfos
            )

        // [][A]_v  (action property: every step satisfies A or leaves v unchanged)
        case .unary(.always, .stutterAction):
            guard case .unary(.always, let step) = expr else { return nil }
            for id in graph.states.indices {
                for edge in graph.edges[id] {
                    var e = env
                    e.state = graph.states[id].values
                    e.nextState = graph.states[edge.target].values
                    if try !evaluator.evalBool(step, in: e) {
                        var steps = graph.reconstructTrace(to: id)
                        steps.append(
                            TraceStep(stepIndex: steps.count, action: edge.action, state: graph.states[edge.target])
                        )
                        return Counterexample(kind: .transition, propertyName: propertyName, steps: steps)
                    }
                }
            }
            return nil

        // []P  (always P — safety, or [](A => <>B) == A ~> B)
        case .unary(.always, let inner):
            let expanded = expandNamedTemporal(inner)
            if case .binary(.implies, let p, .unary(.eventually, let q)) = expanded {
                return try checkLeadsTo(propertyName: propertyName, p: p, q: q, env: env, fairnessInfos: fairnessInfos)
            }
            // Pure state safety []P
            for id in graph.states.indices {
                var e = env; e.state = graph.states[id].values
                if try !evaluator.evalBool(expanded, in: e) {
                    // `[]P` for a state predicate is an invariant, and TLC reports it as one.
                    return Counterexample(
                        kind: .invariant, propertyName: propertyName, steps: graph.reconstructTrace(to: id)
                    )
                }
            }
            return nil

        // <>P  (eventually P)
        case .unary(.eventually, let p):
            return try checkEventually(propertyName: propertyName, pred: p, env: env, fairnessInfos: fairnessInfos)

        // P ~> Q  (leads-to: [](P => <>Q))
        case .binary(.leadsTo, let p, let q):
            return try checkLeadsTo(propertyName: propertyName, p: p, q: q, env: env, fairnessInfos: fairnessInfos)

        default:
            // Treat bare state predicate as an invariant checked on initial states
            for initId in graph.initialIds {
                var e = env; e.state = graph.states[initId].values
                if try !evaluator.evalBool(expr, in: e) {
                    return Counterexample(
                        kind: .liveness, propertyName: propertyName, steps: graph.reconstructTrace(to: initId)
                    )
                }
            }
            return nil
        }
    }

    // MARK: - Specific Liveness Properties

    /// `<>P`: Violated iff there exists a fair infinite execution from an initial state staying in `~P`.
    private func checkEventually(
        propertyName: String,
        pred: TLAExpr,
        env: TLAEnv,
        fairnessInfos: [FairnessInfo]
    ) throws -> Counterexample? {
        let notP = try matchingStates(not: true, pred: pred, env: env)
        let allowed = reachable(from: graph.initialIds.filter { notP.contains($0) }, within: notP)
        guard let (anchor, cycle) = findFairLasso(in: allowed, requiredStateSet: nil, fairnessInfos: fairnessInfos) else {
            return nil
        }
        let prefix = shortestPath(
            fromAny: graph.initialIds.filter { allowed.contains($0) }, to: anchor, within: allowed
        )
        return buildLassoCounterexample(propertyName: propertyName, prefix: prefix, cycle: cycle)
    }

    /// `P ~> Q`: Violated iff some reachable `P`-state can reach a fair cycle/stutter avoiding `Q`.
    private func checkLeadsTo(
        propertyName: String,
        p: TLAExpr,
        q: TLAExpr,
        env: TLAEnv,
        fairnessInfos: [FairnessInfo]
    ) throws -> Counterexample? {
        let pStates = try matchingStates(not: false, pred: p, env: env)
        let notQ = try matchingStates(not: true, pred: q, env: env)
        let starts = pStates.intersection(notQ)
        if starts.isEmpty { return nil }

        let allowed = reachable(from: Array(starts), within: notQ)
        guard let (anchor, cycle) = findFairLasso(in: allowed, requiredStateSet: nil, fairnessInfos: fairnessInfos) else {
            return nil
        }
        // Build trace: Init -> pStart -> anchor -> cycle -> anchor
        guard let pPath = shortestPath(fromAny: Array(starts), to: anchor, within: allowed),
              let firstNode = pPath.first else {
            return nil
        }
        let initToP = graph.reconstructTrace(to: firstNode)
        let combinedPrefix = combineInitAndSubpath(initTrace: initToP, subpath: pPath)
        return buildLassoCounterexampleFromSteps(propertyName: propertyName, prefixSteps: combinedPrefix, cycle: cycle)
    }

    /// `[]<>P`: Violated iff some reachable fair cycle/stutter never visits any `P`-state.
    private func checkAlwaysEventually(
        propertyName: String,
        pred: TLAExpr,
        env: TLAEnv,
        fairnessInfos: [FairnessInfo]
    ) throws -> Counterexample? {
        let notP = try matchingStates(not: true, pred: pred, env: env)
        guard let (anchor, cycle) = findFairLasso(in: notP, requiredStateSet: nil, fairnessInfos: fairnessInfos) else {
            return nil
        }
        let prefixSteps = graph.reconstructTrace(to: anchor)
        return buildLassoCounterexampleFromSteps(propertyName: propertyName, prefixSteps: prefixSteps, cycle: cycle)
    }

    /// `<>[]P`: Violated iff some reachable fair cycle/stutter visits `~P` infinitely often
    /// (i.e., contains at least one `~P` state).
    private func checkEventuallyAlways(
        propertyName: String,
        pred: TLAExpr,
        env: TLAEnv,
        fairnessInfos: [FairnessInfo]
    ) throws -> Counterexample? {
        let allStates = Set(graph.states.indices)
        let notP = try matchingStates(not: true, pred: pred, env: env)
        if notP.isEmpty { return nil }
        guard let (anchor, cycle) = findFairLasso(in: allStates, requiredStateSet: notP, fairnessInfos: fairnessInfos) else {
            return nil
        }
        let prefixSteps = graph.reconstructTrace(to: anchor)
        return buildLassoCounterexampleFromSteps(propertyName: propertyName, prefixSteps: prefixSteps, cycle: cycle)
    }

    // MARK: - Fair SCC / Lasso Search (Tarjan + Emerson-Lei Pruning)

    /// Searches `allowedNodes` for a fair infinite run (either a fair stuttering state or a fair cycle).
    /// If `requiredStateSet` is non-nil, the cycle/stutter must contain at least one state from `requiredStateSet`.
    /// Returns `(anchorNode, cycleEdges)` where `cycleEdges` starts at `anchorNode` and ends at `anchorNode`
    /// (or is empty for a single-state stuttering loop on `anchorNode`).
    private func findFairLasso(
        in allowedNodes: Set<Int>,
        requiredStateSet: Set<Int>?,
        fairnessInfos: [FairnessInfo]
    ) -> (anchor: Int, cycle: [(action: String, target: Int)])? {
        guard !allowedNodes.isEmpty else { return nil }

        // 1. Check for a fair stuttering state (a state where NO fairness constraint is enabled)
        let stutterCandidates = allowedNodes.sorted()
        for node in stutterCandidates {
            if let req = requiredStateSet, !req.contains(node) { continue }
            let isFairStutter = fairnessInfos.allSatisfy { !$0.enabledStates.contains(node) }
            if isFairStutter {
                return (anchor: node, cycle: [])
            }
        }

        // 2. Iteratively compute non-trivial SCCs and prune unfair SCCs (Emerson-Lei algorithm)
        var worklist: [Set<Int>] = [allowedNodes]
        while let region = worklist.popLast() {
            let sccs = tarjanSCC(nodes: region)
            for scc in sccs {
                guard isNonTrivialSCC(scc) else { continue }
                if let req = requiredStateSet, scc.isDisjoint(with: req) { continue }

                var failedWeak = false
                var strongViolators: Set<Int> = []
                var witnessEdges: [WitnessEdge] = []

                for info in fairnessInfos {
                    if let edge = findMatchingEdge(in: scc, matching: info.matchingEdges) {
                        witnessEdges.append(edge)
                        continue
                    }
                    switch info.constraint.kind {
                    case .weak:
                        // WF satisfied if at least one state in SCC does NOT enable the action
                        let hasDisabled = scc.contains { !info.enabledStates.contains($0) }
                        if !hasDisabled {
                            failedWeak = true
                        }
                    case .strong:
                        // SF satisfied if NO state in SCC enables the action
                        let enabledInSCC = scc.intersection(info.enabledStates)
                        if !enabledInSCC.isEmpty {
                            strongViolators.formUnion(enabledInSCC)
                        }
                    }
                    if failedWeak { break }
                }

                if failedWeak {
                    // Action is enabled in every state of SCC and never taken in SCC -> no subset can satisfy WF
                    continue
                }
                if !strongViolators.isEmpty {
                    // Remove states where unfulfilled SF action is enabled and re-search remaining sub-SCCs
                    let reduced = scc.subtracting(strongViolators)
                    if !reduced.isEmpty {
                        worklist.append(reduced)
                    }
                    continue
                }

                // This SCC satisfies ALL fairness constraints! Reconstruct a concrete fair cycle inside it.
                let anchor: Int
                if let req = requiredStateSet, let hit = scc.intersection(req).min() {
                    anchor = hit
                } else if let minNode = scc.min() {
                    anchor = minNode
                } else {
                    continue
                }

                // Collect nodes/edges we must visit to witness all fairness constraints (and `requiredStateSet`)
                var requiredNodes: [Int] = []
                if let req = requiredStateSet, !req.contains(anchor), let r = scc.intersection(req).min() {
                    requiredNodes.append(r)
                }
                for info in fairnessInfos where !witnessEdges
                    .contains(where: { info.matchingEdges.contains(EdgeKey(from: $0.from, to: $0.to)) }) {
                    // Must visit a disabled state for WF
                    if info.constraint.kind == .weak,
                       let disabled = scc.first(where: { !info.enabledStates.contains($0) }) {
                        requiredNodes.append(disabled)
                    }
                }

                let cycle = buildCycle(in: scc, anchor: anchor, witnessEdges: witnessEdges, witnessNodes: requiredNodes)
                return (anchor: anchor, cycle: cycle)
            }
        }

        return nil
    }

    private func buildCycle(
        in scc: Set<Int>,
        anchor: Int,
        witnessEdges: [WitnessEdge],
        witnessNodes: [Int]
    ) -> [(action: String, target: Int)] {
        var cycle: [(action: String, target: Int)] = []
        var cursor = anchor

        for edge in witnessEdges {
            if cursor != edge.from, let path = shortestEdgePath(from: cursor, to: edge.from, within: scc) {
                cycle.append(contentsOf: path)
            }
            cycle.append((action: edge.action, target: edge.to))
            cursor = edge.to
        }

        for node in witnessNodes {
            if cursor != node, let path = shortestEdgePath(from: cursor, to: node, within: scc) {
                cycle.append(contentsOf: path)
                cursor = node
            }
        }

        // Return to anchor (ensure at least one edge in the cycle)
        if cursor != anchor {
            if let back = shortestEdgePath(from: cursor, to: anchor, within: scc) {
                cycle.append(contentsOf: back)
            }
        } else if cycle.isEmpty {
            // Find any non-empty closed walk from anchor back to anchor in SCC
            for e in graph.edges[anchor] where scc.contains(e.target) {
                cycle.append(e)
                if e.target != anchor, let back = shortestEdgePath(from: e.target, to: anchor, within: scc) {
                    cycle.append(contentsOf: back)
                }
                break
            }
        }

        return cycle
    }

    // MARK: - Graph Helpers & Tarjan's SCC

    private func tarjanSCC(nodes: Set<Int>) -> [Set<Int>] {
        var index = 0
        var indices: [Int: Int] = [:]
        var lowlink: [Int: Int] = [:]
        var onStack: Set<Int> = []
        var stack: [Int] = []
        var result: [Set<Int>] = []

        // Iterative Tarjan: an explicit work stack avoids overflowing the call stack on deep (chain-like) graphs.
        struct Frame {
            let node: Int
            let successors: [Int]
            var next: Int
        }

        func successors(of v: Int) -> [Int] {
            graph.edges[v].map(\.target).filter { nodes.contains($0) }
        }

        func open(_ v: Int) -> Frame {
            indices[v] = index
            lowlink[v] = index
            index += 1
            stack.append(v)
            onStack.insert(v)
            return Frame(node: v, successors: successors(of: v), next: 0)
        }

        for root in nodes.sorted() where indices[root] == nil {
            var work: [Frame] = [open(root)]
            while var frame = work.popLast() {
                let v = frame.node
                if frame.next < frame.successors.count {
                    let w = frame.successors[frame.next]
                    frame.next += 1
                    work.append(frame)
                    if indices[w] == nil {
                        work.append(open(w))
                    } else if onStack.contains(w), let curLow = lowlink[v], let targetIdx = indices[w] {
                        lowlink[v] = min(curLow, targetIdx)
                    }
                    continue
                }

                // All successors processed: close `v` and propagate its lowlink to the parent frame.
                if lowlink[v] == indices[v] {
                    var component: Set<Int> = []
                    while let w = stack.popLast() {
                        onStack.remove(w)
                        component.insert(w)
                        if w == v { break }
                    }
                    result.append(component)
                }
                if let parent = work.last?.node, let parentLow = lowlink[parent], let childLow = lowlink[v] {
                    lowlink[parent] = min(parentLow, childLow)
                }
            }
        }
        return result
    }

    private func isNonTrivialSCC(_ scc: Set<Int>) -> Bool {
        if scc.count > 1 { return true }
        guard let single = scc.first else { return false }
        return graph.edges[single].contains { $0.target == single }
    }

    private func findMatchingEdge(in scc: Set<Int>, matching: Set<EdgeKey>) -> WitnessEdge? {
        for u in scc.sorted() {
            for e in graph.edges[u] where scc.contains(e.target) {
                if matching.contains(EdgeKey(from: u, to: e.target)) {
                    return WitnessEdge(from: u, action: e.action, to: e.target)
                }
            }
        }
        return nil
    }

    private func reachable(from starts: [Int], within allowed: Set<Int>) -> Set<Int> {
        var visited: Set<Int> = []
        var queue: [Int] = []
        for s in starts where allowed.contains(s) {
            if visited.insert(s).inserted { queue.append(s) }
        }
        var head = 0
        while head < queue.count {
            let u = queue[head]; head += 1
            for e in graph.edges[u] where allowed.contains(e.target) {
                if visited.insert(e.target).inserted {
                    queue.append(e.target)
                }
            }
        }
        return visited
    }

    private func shortestPath(fromAny starts: [Int], to target: Int, within allowed: Set<Int>) -> [Int]? {
        var parent: [Int: Int] = [:]
        var visited: Set<Int> = []
        var queue: [Int] = []
        for s in starts where allowed.contains(s) {
            if s == target { return [s] }
            if visited.insert(s).inserted { queue.append(s) }
        }
        var head = 0
        while head < queue.count {
            let u = queue[head]; head += 1
            for e in graph.edges[u] where allowed.contains(e.target) {
                if visited.insert(e.target).inserted {
                    parent[e.target] = u
                    if e.target == target {
                        var path = [target]
                        var cur = target
                        while let p = parent[cur] {
                            path.append(p)
                            cur = p
                        }
                        return path.reversed()
                    }
                    queue.append(e.target)
                }
            }
        }
        return nil
    }

    private func shortestEdgePath(from start: Int, to target: Int, within allowed: Set<Int>) -> [(
        action: String, target: Int
    )]? {
        if start == target { return [] }
        var parent: [Int: (from: Int, action: String)] = [:]
        var visited: Set<Int> = [start]
        var queue = [start]
        var head = 0
        while head < queue.count {
            let u = queue[head]; head += 1
            for e in graph.edges[u] where allowed.contains(e.target) {
                if visited.insert(e.target).inserted {
                    parent[e.target] = (from: u, action: e.action)
                    if e.target == target {
                        var path: [(action: String, target: Int)] = []
                        var cur = target
                        while let p = parent[cur] {
                            path.append((action: p.action, target: cur))
                            cur = p.from
                        }
                        return path.reversed()
                    }
                    queue.append(e.target)
                }
            }
        }
        return nil
    }

    // MARK: - Fairness Precomputation & Counterexample Formatting

    private func precomputeFairness() throws -> [FairnessInfo] {
        var infos: [FairnessInfo] = []
        for constraint in fairness {
            var enabledStates: Set<Int> = []
            var matchingEdges: Set<EdgeKey> = []

            for stateId in graph.states.indices {
                let state = graph.states[stateId]
                let transitions = try evaluator.enumerateTransitions(actionExpr: constraint.action, from: state)
                for t in transitions {
                    // Check <<Action>>_vars (at least one variable in `vars` changes)
                    let changed = constraint.vars.contains { v in state.values[v] != t.nextState.values[v] }
                    if changed {
                        enabledStates.insert(stateId)
                        if let targetId = graph.stateToId[t.nextState] {
                            matchingEdges.insert(EdgeKey(from: stateId, to: targetId))
                        }
                    }
                }
            }

            infos.append(
                FairnessInfo(
                    constraint: constraint,
                    enabledStates: enabledStates,
                    matchingEdges: matchingEdges
                )
            )
        }
        return infos
    }

    private func matchingStates(not invert: Bool, pred: TLAExpr, env: TLAEnv) throws -> Set<Int> {
        var result: Set<Int> = []
        for id in graph.states.indices {
            var e = env; e.state = graph.states[id].values
            let val = try evaluator.evalBool(pred, in: e)
            if invert ? !val : val {
                result.insert(id)
            }
        }
        return result
    }

    private func expandBounds(_ bounds: [TLAQuantifierBound], in env: TLAEnv) throws -> [[String: TLAValue]] {
        var results: [[String: TLAValue]] = [[:]]
        for bound in bounds {
            for name in bound.names {
                var next: [[String: TLAValue]] = []
                for partial in results {
                    let dom = try evaluator.evalSet(bound.domain, in: env.withLocals(partial))
                    for v in dom {
                        var copy = partial; copy[name] = v; next.append(copy)
                    }
                }
                results = next
            }
        }
        return results
    }

    private func buildLassoCounterexample(
        propertyName: String,
        prefix: [Int]?,
        cycle: [(action: String, target: Int)]
    ) -> Counterexample {
        var steps: [TraceStep] = []
        if let prefix, !prefix.isEmpty {
            steps.append(TraceStep(stepIndex: 0, action: "Init", state: graph.states[prefix[0]]))
            for i in 1..<prefix.count {
                let u = prefix[i - 1], v = prefix[i]
                let act = graph.edges[u].first(where: { $0.target == v })?.action ?? "Next"
                steps.append(TraceStep(stepIndex: steps.count, action: act, state: graph.states[v]))
            }
        }
        return buildLassoCounterexampleFromSteps(propertyName: propertyName, prefixSteps: steps, cycle: cycle)
    }

    private func combineInitAndSubpath(initTrace: [TraceStep], subpath: [Int]) -> [TraceStep] {
        var steps = initTrace
        if subpath.count > 1 {
            for i in 1..<subpath.count {
                let u = subpath[i - 1], v = subpath[i]
                let act = graph.edges[u].first(where: { $0.target == v })?.action ?? "Next"
                steps.append(TraceStep(stepIndex: steps.count, action: act, state: graph.states[v]))
            }
        }
        return steps
    }

    private func buildLassoCounterexampleFromSteps(
        propertyName: String,
        prefixSteps: [TraceStep],
        cycle: [(action: String, target: Int)]
    ) -> Counterexample {
        var steps = prefixSteps
        let loopStart = max(0, steps.count - 1)
        if cycle.isEmpty {
            // Stuttering counterexample on the last state
            if let last = steps.last {
                steps.append(TraceStep(stepIndex: steps.count, action: "Stuttering", state: last.state))
            }
        } else {
            // Append cycle steps (omit final return state since `loopStartIndex` already points back to anchor)
            for (idx, edge) in cycle.enumerated() {
                if idx == cycle.count - 1, edge.target == graph.stateToId[steps[loopStart].state] {
                    break
                }
                steps.append(TraceStep(stepIndex: steps.count, action: edge.action, state: graph.states[edge.target]))
            }
        }
        return Counterexample(
            kind: .liveness,
            propertyName: propertyName,
            steps: steps,
            loopStartIndex: loopStart
        )
    }
}
