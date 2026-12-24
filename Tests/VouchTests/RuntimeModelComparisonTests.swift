import Foundation
import Testing
import Vouch
import VouchTesting

/// Compares the verifier with a second, plain model of what `ViewModel` does, on random machines.
///
/// This model keeps every task by itself, with the dispatch that started it, and merges nothing. It shares no code
/// with the verifier, so a step that the verifier leaves out shows up as a missing state.
@Suite("The verifier against a plain model of the runtime")
struct RuntimeModelComparisonTests {
    private struct Generator: RandomNumberGenerator {
        var state: UInt64

        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var mixed = state
            mixed = (mixed ^ (mixed >> 30)) &* 0xBF58_476D_1CE4_E5B9
            mixed = (mixed ^ (mixed >> 27)) &* 0x94D0_49BB_1331_11EB
            return mixed ^ (mixed >> 31)
        }
    }

    /// Everything a machine does, as tables. Intents 0 to 2 are the user's, 3 to 5 are replies, 6 and 7 cancel.
    ///
    /// The state remembers every intent, so a missing order of events is a missing state.
    private struct Machine: StateMachine {
        struct State: Hashable, Sendable {
            var mode = 0
            var intents: [Int] = []
        }

        var next: [[Int]]
        var starts: [[[Int]]]
        var answers: [[Int]]
        var ends: [[Int]]
        var streams: Set<Int>
        var groups: [Int: Int]
        var replaces: Set<Int>
        var stoppedBy: [Set<Int>]
        var cancels: [Int: Int]
        let initialState = State()

        init(using random: inout Generator) {
            func some(_ count: Int, _ range: Range<Int>, _ random: inout Generator) -> [Int] {
                (0..<count).map { _ in Int.random(in: range, using: &random) }
            }
            next = (0..<4).map { _ in some(8, 0..<4, &random) }
            starts = (0..<4).map { _ in
                (0..<8).map { intent in
                    // Replies start nothing, so that every run ends.
                    let most = intent < 3 ? 2 : intent < 6 ? 0 : 1
                    return some(Int.random(in: 0...most, using: &random), 0..<3, &random)
                }
            }
            answers = (0..<3).map { _ in some(Int.random(in: 0...2, using: &random), 3..<6, &random) }
            ends = (0..<3).map { _ in some(1, 3..<6, &random) }
            streams = Set(some(1, 0..<4, &random))
            groups = Bool.random(using: &random) ? [0: 0, 1: 0] : [:]
            replaces = Set(some(1, 0..<3, &random))
            stoppedBy = (0..<3).map { _ in Set(some(1, 0..<20, &random)) }
            cancels = [0: 6, 1: 7].filter { _ in Int.random(in: 0..<4, using: &random) > 0 }
        }

        func reduce(_ state: inout State, intent: Int) -> [Int] {
            let before = state.mode
            state.mode = next[before][intent]
            state.intents.append(intent)
            return starts[before][intent]
        }

        func outcomes(of work: Int) -> [Int] {
            answers[work]
        }

        func terminalOutcomes(of work: Int) -> [Int] {
            streams.contains(work) ? ends[work] : []
        }

        func workMetadata(for work: Int) -> WorkMetadata {
            WorkMetadata(
                cancelGroup: groups[work].map { "\($0)" }, cancelsPreviousInGroup: replaces.contains(work),
                isStreaming: streams.contains(work)
            )
        }

        func shouldCancel(_ work: Int, on intent: Int, state _: State) -> Bool {
            stoppedBy[work].contains(intent)
        }

        func cancellationIntent(for intent: Int) -> Int? {
            cancels[intent]
        }
    }

    private struct Job: Hashable {
        var id: Int
        var work: Int
        var origin: Int
        var dispatch: Int
        var emitted = 0
        var isLate = false
    }

    private struct World: Hashable {
        var state = Machine.State()
        var jobs: [Job] = []
        var sent = [0, 0, 0]
        var count = 0
    }

    private struct Runtime {
        let machine: Machine
        let budget: Int
        let races: Bool
        let silent: Bool
        /// `true` to deliver the intents of one `cancel(where:)` in any order, as the verifier does. The runtime uses
        /// the order the work was launched in.
        let anyOrder: Bool
        let maxEmissions = 1

        /// The worlds after `intent`, with each choice of late results, given what an outside cancellation removed.
        func send(_ intent: Int, _ world: World, removed outside: [Job] = []) -> [World] {
            var world = world
            let started = machine.reduce(&world.state, intent: intent)
            let replaced = Set(started.filter { machine.replaces.contains($0) }.compactMap { machine.groups[$0] })
            let (stopped, kept) = world.jobs.reduce(into: ([Job](), [Job]())) { out, job in
                let isStopped = !job.isLate && (
                    machine.shouldCancel(job.work, on: intent, state: world.state)
                        || machine.groups[job.work].map(replaced.contains) == true
                )
                if isStopped {
                    out.0.append(job)
                } else {
                    out.1.append(job)
                }
            }
            world.jobs = kept
            let dispatch = world.count
            for work in started {
                world.jobs.append(Job(id: world.count, work: work, origin: intent, dispatch: dispatch))
                world.count += 1
            }
            var worlds = [world]
            guard races else { return worlds }
            for job in outside + stopped {
                var late = job
                late.isLate = true
                worlds += worlds.map { world in
                    var world = world
                    world.jobs.append(late)
                    return world
                }
            }
            return worlds
        }

        func cancel(_ removed: [Job], _ world: World, seen: inout Set<Machine.State>) -> [World] {
            var after = world
            let ids = Set(removed.map(\.id))
            after.jobs.removeAll { ids.contains($0.id) && !$0.isLate }
            var origins: [Int] = []
            for job in removed.sorted(by: { $0.id < $1.id }) where !origins.contains(job.origin) {
                origins.append(job.origin)
            }
            let orders = anyOrder && origins.count == 2 ? [origins, origins.reversed()] : [origins]
            return orders.flatMap { order in
                var worlds = [after]
                for (index, origin) in order.enumerated() {
                    guard let intent = machine.cancels[origin] else { continue }
                    worlds = worlds.flatMap { send(intent, $0, removed: index == 0 ? removed : []) }
                    seen.formUnion(worlds.map(\.state))
                }
                return worlds
            }
        }

        func steps(_ world: World, seen: inout Set<Machine.State>) -> [World] {
            var out: [World] = []
            for intent in 0..<3 where world.sent[intent] < budget {
                var next = world
                next.sent[intent] += 1
                out += send(intent, next)
            }
            let registered = world.jobs.filter { !$0.isLate }
            let cancellable = registered.filter { machine.cancels[$0.origin] != nil }
            for jobs in Dictionary(grouping: cancellable, by: \.dispatch).values {
                out += cancel(jobs, world, seen: &seen)
            }
            let byOrigin = Array(Dictionary(grouping: cancellable, by: \.origin).values)
            for jobs in byOrigin {
                out += cancel(jobs, world, seen: &seen)
            }
            if byOrigin.count > 1 {
                out += cancel(cancellable, world, seen: &seen)
            }
            if silent {
                let others = registered.filter { machine.cancels[$0.origin] == nil }
                let drops = Array(Dictionary(grouping: others, by: \.dispatch).values)
                    + Array(Dictionary(grouping: others, by: \.origin).values) + [world.jobs]
                for jobs in drops {
                    var next = world
                    let ids = Set(jobs.map(\.id))
                    next.jobs.removeAll { ids.contains($0.id) }
                    out.append(next)
                }
            }
            for (index, job) in world.jobs.enumerated() {
                var without = world
                without.jobs.remove(at: index)
                let isStream = machine.streams.contains(job.work)
                if isStream, !job.isLate {
                    if job.emitted < maxEmissions {
                        var next = world
                        next.jobs[index].emitted += 1
                        out += machine.answers[job.work].flatMap { send($0, next) }
                    }
                    out += machine.ends[job.work].flatMap { send($0, without) }
                } else {
                    let results = machine.answers[job.work] + (isStream ? machine.ends[job.work] : [])
                    out += results.isEmpty ? [without] : results.flatMap { send($0, without) }
                }
            }
            return out
        }

        /// The states reached, or `nil` when there are too many worlds to try.
        func reach() -> Set<Machine.State>? {
            var seen: Set<Machine.State> = [Machine.State()]
            var worlds: Set<World> = [World()]
            var frontier = [World()]
            while let world = frontier.popLast() {
                for next in steps(world, seen: &seen) {
                    // Numbers only tell tasks apart, so give out the lowest ones again.
                    var next = next
                    let dispatches = Dictionary(grouping: next.jobs, by: \.dispatch)
                    var number: [Int: Int] = [:]
                    next.jobs.sort { ($0.id, $0.isLate ? 1 : 0) < ($1.id, $1.isLate ? 1 : 0) }
                    for index in next.jobs.indices {
                        let old = next.jobs[index].dispatch
                        number[old] = number[old] ?? index
                        next.jobs[index].id = index
                        next.jobs[index].dispatch = dispatches[old] == nil ? old : number[old] ?? old
                    }
                    next.count = next.jobs.count
                    seen.insert(next.state)
                    guard next.jobs.count <= 6, worlds.insert(next).inserted else { continue }
                    frontier.append(next)
                }
                if worlds.count > 4000 {
                    return nil
                }
            }
            return seen
        }
    }

    private final class Seen: @unchecked Sendable {
        private let lock = NSLock()
        private var states: Set<Machine.State> = []

        func insert(_ state: Machine.State) {
            lock.withLock { _ = states.insert(state) }
        }

        var all: Set<Machine.State> {
            lock.withLock { states }
        }
    }

    @Test("Both reach the same states", arguments: 0..<150)
    func reachTheSameStates(seed: Int) {
        var random = Generator(state: UInt64(seed) &* 7919)
        // Draw again until the machine is small enough to try everything.
        while true {
            let machine = Machine(using: &random)
            let races = Bool.random(using: &random)
            let silent = Int.random(in: 0..<3, using: &random) == 0
            func runtime(anyOrder: Bool) -> Set<Machine.State>? {
                Runtime(machine: machine, budget: 1, races: races, silent: silent, anyOrder: anyOrder).reach()
            }
            guard let states = runtime(anyOrder: true), let inLaunchOrder = runtime(anyOrder: false) else { continue }
            compare(machine, races: races, silent: silent, states: states, inLaunchOrder: inLaunchOrder)
            return
        }
    }

    private func compare(
        _ machine: Machine, races: Bool, silent: Bool, states: Set<Machine.State>, inLaunchOrder: Set<Machine.State>
    ) {
        let seen = Seen()
        let result = machine.verify {
            allow(0).upTo(1)
            allow(1).upTo(1)
            allow(2).upTo(1)
            maxInFlightWork(6)
            maxStreamEmissions(1)
            allowBoundedExploration()
            if races {
                simulateCancelRaces()
            }
            if silent {
                simulateSilentCancellation()
            }
            always("seen") { state in
                seen.insert(state)
                return true
            }
        }
        #expect(result.passed)
        #expect(seen.all.isSuperset(of: inLaunchOrder))
        #expect(seen.all == states)
    }
}
