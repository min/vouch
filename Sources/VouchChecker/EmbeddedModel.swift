import Foundation
import VouchCore

/// Protocol for directly model-checking native Swift `Hashable` value types inside `swift test`
/// with zero transpilation overhead (Stateright-style embedded model checking).
public protocol TLAModel: Sendable {
    associatedtype State: Hashable & Sendable & CustomStringConvertible
    associatedtype Action: Hashable & Sendable & CustomStringConvertible

    /// All initial states of the system.
    var initialStates: [State] { get }

    /// All enabled `(action, nextState)` transitions from `state`.
    func transitions(from state: State) -> [(action: Action, nextState: State)]

    /// Safety invariants checked on every reachable state.
    var invariants: [(name: String, check: @Sendable (State) -> Bool)] { get }

    /// Optional liveness properties (`eventually`, `leadsTo`, `alwaysEventually`) checked under weak fairness.
    var livenessProperties: [EmbeddedLivenessProperty<State>] { get }
}

public extension TLAModel {
    var invariants: [(name: String, check: @Sendable (State) -> Bool)] {
        []
    }

    var livenessProperties: [EmbeddedLivenessProperty<State>] {
        []
    }
}

public enum EmbeddedLivenessProperty<State: Sendable>: Sendable {
    case eventually(name: String, predicate: @Sendable (State) -> Bool)
    case leadsTo(name: String, from: @Sendable (State) -> Bool, to: @Sendable (State) -> Bool)
    case alwaysEventually(name: String, predicate: @Sendable (State) -> Bool)

    public var name: String {
        switch self {
        case .eventually(let n, _): n
        case .leadsTo(let n, _, _): n
        case .alwaysEventually(let n, _): n
        }
    }
}

public struct EmbeddedTraceStep<State: Sendable, Action: Sendable>: Sendable {
    public let stepIndex: Int
    public let action: Action?
    public let state: State
}

public struct EmbeddedCounterexample<State: Sendable, Action: Sendable>: Sendable {
    public let kind: ViolationKind
    public let propertyName: String
    public let steps: [EmbeddedTraceStep<State, Action>]
    public let loopStartIndex: Int?
}

/// An exploration bound that was actually reached by `EmbeddedModelChecker`.
public enum EmbeddedExplorationBound: Sendable, Hashable, CustomStringConvertible {
    /// The distinct-state cap was reached; remaining states were never visited.
    case maxStates(Int)
    /// At least one state at the depth cap still had outgoing transitions that were not followed.
    case maxDepth(Int)

    public var description: String {
        switch self {
        case .maxStates(let limit): "maxStates limit (\(limit)) reached"
        case .maxDepth(let limit): "maxDepth limit (\(limit)) cut off deeper transitions"
        }
    }
}

public struct EmbeddedCheckResult<State: Sendable, Action: Sendable>: Sendable {
    /// `true` only when no violation was found AND the state space was explored exhaustively
    /// (or the checker was created with `allowBoundedExploration: true`).
    public let passed: Bool
    public let counterexample: EmbeddedCounterexample<State, Action>?
    public let statistics: ModelCheckStatistics
    /// Bounds that cut exploration short. When non-empty the run is a bounded check, not a proof.
    public let boundsHit: [EmbeddedExplorationBound]
    /// `false` when liveness properties were declared but skipped because exploration was truncated.
    public let livenessChecked: Bool

    public var isExhaustive: Bool {
        boundsHit.isEmpty
    }

    init(
        passed: Bool,
        counterexample: EmbeddedCounterexample<State, Action>?,
        statistics: ModelCheckStatistics,
        boundsHit: [EmbeddedExplorationBound] = [],
        livenessChecked: Bool = true
    ) {
        self.passed = passed
        self.counterexample = counterexample
        self.statistics = statistics
        self.boundsHit = boundsHit
        self.livenessChecked = livenessChecked
    }
}

/// Exhaustive BFS/DFS model checker operating directly on native Swift `TLAModel` types.
public struct EmbeddedModelChecker<Model: TLAModel>: Sendable {
    public let model: Model
    public let options: ModelCheckOptions
    /// When `false` (the default), a run cut short by `maxStates` or `maxDepth` reports `passed == false`:
    /// it is not a proof. Set to `true` to accept a bounded check (liveness is then not checked).
    public let allowBoundedExploration: Bool

    public init(
        model: Model,
        options: ModelCheckOptions = ModelCheckOptions(),
        allowBoundedExploration: Bool = false
    ) {
        self.model = model
        self.options = options
        self.allowBoundedExploration = allowBoundedExploration
    }

    public func check() -> EmbeddedCheckResult<Model.State, Model.Action> {
        let startTime = Date()
        var states: [Model.State] = []
        var stateToId: [Model.State: Int] = [:]
        var edges: [[(action: Model.Action, target: Int)]] = []
        var parent: [Int: (from: Int, action: Model.Action)] = [:]
        var depth: [Int] = []
        var initialIds: [Int] = []
        // `true` once a node's outgoing transitions were counted, checked, and recorded.
        var expanded: [Bool] = []
        // `true` while a node sits in the frontier waiting to be (re)processed.
        var queued: [Bool] = []
        // Unexpanded nodes sitting at the depth cap that still have outgoing transitions.
        var depthCutNodes: Set<Int> = []

        func intern(_ s: Model.State, d: Int, p: (Int, Model.Action)? = nil) -> (Int, Bool) {
            if let existing = stateToId[s] { return (existing, false) }
            let id = states.count
            states.append(s)
            stateToId[s] = id
            edges.append([])
            depth.append(d)
            expanded.append(false)
            queued.append(true)
            if let p { parent[id] = p }
            return (id, true)
        }

        func trace(to id: Int) -> [EmbeddedTraceStep<Model.State, Model.Action>] {
            var chain: [(action: Model.Action?, id: Int)] = []
            var cur = id
            while let p = parent[cur] {
                chain.append((p.action, cur))
                cur = p.from
            }
            chain.append((nil, cur))
            chain.reverse()
            return chain.enumerated().map { idx, item in
                EmbeddedTraceStep(stepIndex: idx, action: item.action, state: states[item.id])
            }
        }

        func stats(transitions: Int, maxDepth: Int, hitLimit: Bool) -> ModelCheckStatistics {
            ModelCheckStatistics(
                distinctStates: states.count,
                transitionsExplored: transitions,
                maxDepthReached: maxDepth,
                durationSeconds: Date().timeIntervalSince(startTime),
                hitStateLimit: hitLimit
            )
        }

        var frontier: [Int] = []
        var head = 0

        if model.initialStates.isEmpty {
            return EmbeddedCheckResult(
                passed: false,
                counterexample: EmbeddedCounterexample(
                    kind: .invariant,
                    propertyName: "Init",
                    steps: [],
                    loopStartIndex: nil
                ),
                statistics: stats(transitions: 0, maxDepth: 0, hitLimit: false)
            )
        }

        for initState in model.initialStates {
            let (id, inserted) = intern(initState, d: 0)
            if inserted {
                initialIds.append(id)
                frontier.append(id)
                for inv in model.invariants where !inv.check(initState) {
                    return EmbeddedCheckResult(
                        passed: false,
                        counterexample: EmbeddedCounterexample(
                            kind: .invariant, propertyName: inv.name, steps: trace(to: id), loopStartIndex: nil
                        ),
                        statistics: stats(transitions: 0, maxDepth: 0, hitLimit: false)
                    )
                }
            }
        }

        var transitionsExplored = 0
        var maxDepthReached = 0
        var hitLimit = false
        let needEdges = options.checkLiveness && !model.livenessProperties.isEmpty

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

            let nexts = model.transitions(from: states[curId])
            if let limit = options.maxDepth, curDepth >= limit {
                // Not expanded. Only a real truncation if something was actually left unexplored.
                if !nexts.isEmpty { depthCutNodes.insert(curId) }
                continue
            }
            depthCutNodes.remove(curId)

            // A node already expanded is only revisited to relax its successors' depths (DFS + maxDepth).
            let firstExpansion = !expanded[curId]
            expanded[curId] = true

            if firstExpansion, nexts.isEmpty, options.checkDeadlock {
                return EmbeddedCheckResult(
                    passed: false,
                    counterexample: EmbeddedCounterexample(
                        kind: .deadlock, propertyName: "Deadlock", steps: trace(to: curId), loopStartIndex: nil
                    ),
                    statistics: stats(transitions: transitionsExplored, maxDepth: maxDepthReached, hitLimit: false)
                )
            }

            for (act, nextState) in nexts {
                if firstExpansion { transitionsExplored += 1 }
                if stateToId[nextState] == nil, states.count >= options.maxStates {
                    hitLimit = true
                    break
                }
                let (nextId, inserted) = intern(nextState, d: curDepth + 1, p: (curId, act))
                if firstExpansion, needEdges {
                    edges[curId].append((act, nextId))
                }
                if inserted {
                    for inv in model.invariants where !inv.check(nextState) {
                        return EmbeddedCheckResult(
                            passed: false,
                            counterexample: EmbeddedCounterexample(
                                kind: .invariant, propertyName: inv.name, steps: trace(to: nextId),
                                loopStartIndex: nil
                            ),
                            statistics: stats(
                                transitions: transitionsExplored, maxDepth: max(maxDepthReached, curDepth + 1),
                                hitLimit: false
                            )
                        )
                    }
                    frontier.append(nextId)
                } else if options.maxDepth != nil, curDepth + 1 < depth[nextId] {
                    // Reached again by a shorter path (possible under DFS): record the smaller depth and
                    // reprocess, otherwise `maxDepth` would cut states that are within the bound.
                    depth[nextId] = curDepth + 1
                    parent[nextId] = (curId, act)
                    if !queued[nextId] {
                        queued[nextId] = true
                        frontier.append(nextId)
                    }
                }
            }
            if hitLimit { break }
        }

        var boundsHit: [EmbeddedExplorationBound] = []
        if hitLimit { boundsHit.append(.maxStates(options.maxStates)) }
        if let limit = options.maxDepth, !depthCutNodes.isEmpty { boundsHit.append(.maxDepth(limit)) }
        let truncated = !boundsHit.isEmpty

        // Liveness needs the complete reachable graph: on a truncated graph, cut nodes look terminal and
        // real cycles may be missing, so nothing can be concluded either way.
        if needEdges, !truncated {
            for prop in model.livenessProperties {
                if let ce = checkEmbeddedLiveness(
                    prop: prop,
                    states: states,
                    edges: edges,
                    initialIds: initialIds,
                    traceFn: trace
                ) {
                    return EmbeddedCheckResult(
                        passed: false,
                        counterexample: ce,
                        statistics: stats(transitions: transitionsExplored, maxDepth: maxDepthReached, hitLimit: false)
                    )
                }
            }
        }

        // A truncated run found no violation in what it explored, but it is not a proof.
        return EmbeddedCheckResult(
            passed: !truncated || allowBoundedExploration,
            counterexample: nil,
            statistics: stats(transitions: transitionsExplored, maxDepth: maxDepthReached, hitLimit: hitLimit),
            boundsHit: boundsHit,
            livenessChecked: !(needEdges && truncated)
        )
    }

    private func checkEmbeddedLiveness(
        prop: EmbeddedLivenessProperty<Model.State>,
        states: [Model.State],
        edges: [[(action: Model.Action, target: Int)]],
        initialIds: [Int],
        traceFn: (Int) -> [EmbeddedTraceStep<Model.State, Model.Action>]
    ) -> EmbeddedCounterexample<Model.State, Model.Action>? {
        let allowed: Set<Int>
        switch prop {
        case .eventually(_, let pred):
            let notP = Set(states.indices.filter { !pred(states[$0]) })
            allowed = reachable(from: initialIds.filter { notP.contains($0) }, within: notP, edges: edges)
        case .leadsTo(_, let fromPred, let toPred):
            let pSet = Set(states.indices.filter { fromPred(states[$0]) })
            let notQ = Set(states.indices.filter { !toPred(states[$0]) })
            allowed = reachable(from: Array(pSet.intersection(notQ)), within: notQ, edges: edges)
        case .alwaysEventually(_, let pred):
            allowed = Set(states.indices.filter { !pred(states[$0]) })
        }

        // 1. Terminal (deadlocked) state inside `allowed` violates liveness
        for u in allowed.sorted() where edges[u].isEmpty {
            let steps = traceFn(u)
            return EmbeddedCounterexample(
                kind: .liveness, propertyName: prop.name, steps: steps, loopStartIndex: steps.count - 1
            )
        }

        // 2. Non-trivial SCC inside `allowed` violates liveness
        let sccs = tarjan(nodes: allowed, edges: edges)
        for scc in sccs {
            let nonTrivial: Bool = if scc.count > 1 {
                true
            } else if let single = scc.first {
                edges[single].contains { $0.target == single }
            } else {
                false
            }
            if nonTrivial, let anchor = scc.min() {
                // Lasso: the prefix to `anchor`, then one cycle inside the SCC back to `anchor`.
                var steps = traceFn(anchor)
                let loopStart = steps.count - 1
                for hop in cycle(through: anchor, within: scc, edges: edges) {
                    steps.append(EmbeddedTraceStep(
                        stepIndex: steps.count,
                        action: hop.action,
                        state: states[hop.target]
                    ))
                }
                return EmbeddedCounterexample(
                    kind: .liveness, propertyName: prop.name, steps: steps, loopStartIndex: loopStart
                )
            }
        }
        return nil
    }

    private func reachable(from starts: [Int], within allowed: Set<Int>, edges: [[(action: Model.Action, target: Int)]])
        -> Set<Int> {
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

    /// Shortest cycle from `anchor` back to itself staying inside `scc`.
    private func cycle(
        through anchor: Int,
        within scc: Set<Int>,
        edges: [[(action: Model.Action, target: Int)]]
    ) -> [(action: Model.Action, target: Int)] {
        var cameFrom: [Int: (prev: Int, edge: (action: Model.Action, target: Int))] = [:]
        var queue = [anchor]
        var head = 0
        var closing: (prev: Int, edge: (action: Model.Action, target: Int))?
        search: while head < queue.count {
            let u = queue[head]; head += 1
            for e in edges[u] where scc.contains(e.target) {
                if e.target == anchor {
                    closing = (u, e)
                    break search
                }
                if cameFrom[e.target] == nil {
                    cameFrom[e.target] = (u, e)
                    queue.append(e.target)
                }
            }
        }
        guard let closing else { return [] }
        var out = [closing.edge]
        var cur = closing.prev
        while let hop = cameFrom[cur] {
            out.append(hop.edge)
            cur = hop.prev
        }
        return out.reversed()
    }

    /// Iterative Tarjan SCC (an explicit stack, so deep graphs cannot overflow the call stack).
    private func tarjan(nodes: Set<Int>, edges: [[(action: Model.Action, target: Int)]]) -> [Set<Int>] {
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
