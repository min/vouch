import Foundation
import VerityCore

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

public struct EmbeddedCheckResult<State: Sendable, Action: Sendable>: Sendable {
    public let passed: Bool
    public let counterexample: EmbeddedCounterexample<State, Action>?
    public let statistics: ModelCheckStatistics
}

/// Exhaustive BFS/DFS model checker operating directly on native Swift `TLAModel` types.
public struct EmbeddedModelChecker<Model: TLAModel>: Sendable {
    public let model: Model
    public let options: ModelCheckOptions

    public init(model: Model, options: ModelCheckOptions = ModelCheckOptions()) {
        self.model = model
        self.options = options
    }

    public func check() -> EmbeddedCheckResult<Model.State, Model.Action> {
        let startTime = Date()
        var states: [Model.State] = []
        var stateToId: [Model.State: Int] = [:]
        var edges: [[(action: Model.Action, target: Int)]] = []
        var parent: [Int: (from: Int, action: Model.Action)] = [:]
        var depth: [Int] = []
        var initialIds: [Int] = []

        func intern(_ s: Model.State, d: Int, p: (Int, Model.Action)? = nil) -> (Int, Bool) {
            if let existing = stateToId[s] { return (existing, false) }
            let id = states.count
            states.append(s)
            stateToId[s] = id
            edges.append([])
            depth.append(d)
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
            let curDepth = depth[curId]
            if curDepth > maxDepthReached { maxDepthReached = curDepth }
            if let limit = options.maxDepth, curDepth >= limit { continue }

            let nexts = model.transitions(from: states[curId])
            if nexts.isEmpty, options.checkDeadlock {
                return EmbeddedCheckResult(
                    passed: false,
                    counterexample: EmbeddedCounterexample(
                        kind: .deadlock, propertyName: "Deadlock", steps: trace(to: curId), loopStartIndex: nil
                    ),
                    statistics: stats(transitions: transitionsExplored, maxDepth: maxDepthReached, hitLimit: false)
                )
            }

            for (act, nextState) in nexts {
                transitionsExplored += 1
                let (nextId, inserted) = intern(nextState, d: curDepth + 1, p: (curId, act))
                if needEdges {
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
                    if states.count >= options.maxStates {
                        hitLimit = true
                        break
                    }
                    frontier.append(nextId)
                }
            }
            if hitLimit { break }
        }

        // Check embedded liveness properties (under weak fairness of Next: terminal states or cycles)
        if needEdges, !hitLimit {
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

        return EmbeddedCheckResult(
            passed: true,
            counterexample: nil,
            statistics: stats(transitions: transitionsExplored, maxDepth: maxDepthReached, hitLimit: hitLimit)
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
                let prefix = traceFn(anchor)
                return EmbeddedCounterexample(
                    kind: .liveness, propertyName: prop.name, steps: prefix, loopStartIndex: prefix.count - 1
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

    private func tarjan(nodes: Set<Int>, edges: [[(action: Model.Action, target: Int)]]) -> [Set<Int>] {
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
