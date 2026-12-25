import Foundation
import os
import Testing
import Vouch
@testable import VouchTesting

/// Compares the verifier with a second, plain model of what `ViewModel` does, on random machines.
///
/// This model keeps every task by itself, with the dispatch that started it, and merges nothing. It shares no code
/// with the verifier. The two are compared step by step, so that a step that the verifier leaves out or makes up shows.
@Suite("The verifier against a plain model of the runtime")
struct RuntimeModelComparisonTests {
    /// How many machines to try. `VOUCH_RANDOM_MACHINES=150` takes minutes; run it after a change to the verifier.
    private static let seeds = 0..<(ProcessInfo.processInfo.environment["VOUCH_RANDOM_MACHINES"]
        .flatMap(Int.init) ?? 25)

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
    /// The state remembers every intent, so a missing order of events is a missing state. Without that, the machine can
    /// go around forever, which is what rules about time are about.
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
        let remembers: Bool
        let initialState = State()

        init(remembers: Bool = true, using random: inout Generator) {
            self.remembers = remembers
            func some(_ count: Int, _ range: Range<Int>, _ random: inout Generator) -> [Int] {
                (0..<count).map { _ in Int.random(in: range, using: &random) }
            }
            next = (0..<4).map { _ in some(8, 0..<4, &random) }
            starts = (0..<4).map { _ in
                (0..<8).map { intent in
                    // Replies start nothing when every run must end.
                    let most = intent < 3 ? 2 : intent < 6 && remembers ? 0 : 1
                    return some(Int.random(in: 0...most, using: &random), 0..<3, &random)
                }
            }
            answers = (0..<3).map { _ in some(Int.random(in: 0...2, using: &random), 3..<6, &random) }
            ends = (0..<3).map { _ in some(Int.random(in: 0...1, using: &random), 3..<6, &random) }
            streams = Set(some(1, 0..<4, &random))
            groups = Bool.random(using: &random) ? [0: 0, 1: 0] : [:]
            replaces = Set(some(1, 0..<3, &random))
            stoppedBy = (0..<3).map { _ in Set(some(1, 0..<20, &random)) }
            cancels = [0: 6, 1: 7].filter { _ in Int.random(in: 0..<4, using: &random) > 0 }
        }

        /// Makes it likely that only running tasks lead back to mode 0: leaving it starts work, replies mostly go back,
        /// and what the user does meanwhile mostly starts nothing.
        mutating func waitForTasks(using random: inout Generator) {
            for intent in 0..<3 where next[0][intent] != 0 && starts[0][intent].isEmpty {
                starts[0][intent] = [Int.random(in: 0..<3, using: &random)]
            }
            for mode in 1..<4 {
                for intent in 0..<3 where Int.random(in: 0..<4, using: &random) > 0 {
                    starts[mode][intent] = []
                    next[mode][intent] = mode
                }
                for intent in 3..<6 where Bool.random(using: &random) {
                    next[mode][intent] = 0
                }
            }
        }

        func reduce(_ state: inout State, intent: Int) -> [Int] {
            let before = state.mode
            state.mode = next[before][intent]
            if remembers { state.intents.append(intent) }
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
        /// The modes between this world and the one before it, while the intents of one cancellation follow each other.
        var passed: [Int] = []

        var view: View {
            View(state: state, work: jobs.filter { !$0.isLate }.map(\.work).sorted())
        }
    }

    /// What a rule can see: the state, and the work that is running.
    private struct View: Hashable {
        let state: Machine.State
        let work: [Int]
    }

    private struct Step: Hashable {
        let from: View
        let to: View
    }

    private struct Runtime {
        let machine: Machine
        let races: Bool
        let silent: Bool
        /// Whether the user can send each intent only once.
        var sendsOnce = true
        var maxJobs = 6
        let maxEmissions = 1
        var steps: Set<Step> = []
        /// Whether some world had more than `maxJobs`.
        var isCut = false
        /// Whether the last answer of `canAvoid` depends on which tasks end: there are worlds without the mode, and in
        /// each of them runs a task that can end.
        var dependsOnTasks = false

        /// The worlds that `world` can be, given which of the `cancelled` tasks still deliver a result.
        private func late(_ cancelled: [Job], _ world: World) -> [World] {
            var worlds = [world]
            guard races else { return worlds }
            for job in cancelled where !replies(of: job).isEmpty {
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

        /// What the job can still send, if it can send only one thing.
        private func replies(of job: Job) -> [Int] {
            guard machine.streams.contains(job.work) else { return machine.answers[job.work] }
            return (job.emitted < maxEmissions ? machine.answers[job.work] : []) + machine.ends[job.work]
        }

        /// The worlds after `intent`, given what an outside cancellation removed.
        private func send(_ intent: Int, _ world: World, removed outside: [Job] = []) -> [World] {
            var world = world
            let started = machine.reduce(&world.state, intent: intent)
            let replaced = Set(started.filter { machine.replaces.contains($0) }.compactMap { machine.groups[$0] })
            let state = world.state
            func isStopped(_ job: Job) -> Bool {
                !job.isLate && (
                    machine.shouldCancel(job.work, on: intent, state: state)
                        || machine.groups[job.work].map(replaced.contains) == true
                )
            }
            let stopped = world.jobs.filter(isStopped)
            world.jobs.removeAll(where: isStopped)
            let dispatch = world.count
            for work in started {
                world.jobs.append(Job(id: world.count, work: work, origin: intent, dispatch: dispatch))
                world.count += 1
            }
            return late(outside + stopped, world)
        }

        private mutating func follow(_ world: World, _ next: [World]) -> [World] {
            isCut = isCut || next.contains { $0.jobs.count > maxJobs }
            let next = next.filter { $0.jobs.count <= maxJobs }
            steps.formUnion(next.map { Step(from: world.view, to: $0.view) })
            return next
        }

        /// One cancellation of `removed`, all at once, and then the intents that follow from it.
        private mutating func cancel(_ removed: [Job], _ world: World) -> [World] {
            var after = world
            let ids = Set(removed.map(\.id))
            after.jobs.removeAll { ids.contains($0.id) && !$0.isLate }
            var intents: [Int] = []
            var origins: Set<Int> = []
            for job in removed.sorted(by: { $0.id < $1.id }) where origins.insert(job.origin).inserted {
                if let intent = machine.cancels[job.origin] { intents.append(intent) }
            }
            guard !intents.isEmpty else { return follow(world, late(removed, after)) }
            var worlds = follow(world, send(intents[0], after, removed: removed))
            for intent in intents.dropFirst() {
                worlds = worlds.flatMap { world in
                    follow(world, send(intent, world)).map { next in
                        var next = next
                        next.passed.append(world.state.mode)
                        return next
                    }
                }
            }
            return worlds
        }

        private mutating func next(_ world: World) -> [World] {
            var out: [World] = []
            for intent in 0..<3 where world.sent[intent] < 1 {
                var next = world
                if sendsOnce { next.sent[intent] += 1 }
                out += follow(world, send(intent, next))
            }
            let registered = world.jobs.filter { !$0.isLate && (silent || machine.cancels[$0.origin] != nil) }
            for jobs in Dictionary(grouping: registered, by: \.dispatch).values {
                out += cancel(jobs, world)
            }
            // Any choice of the intents, for `cancel(where:)`.
            var choices: [[Job]] = [[]]
            for jobs in Dictionary(grouping: registered, by: \.origin).values {
                choices += choices.map { $0 + jobs }
            }
            for jobs in choices.dropFirst() {
                out += cancel(jobs, world)
            }
            if silent, !registered.isEmpty {
                var without = world
                without.jobs.removeAll { !$0.isLate }
                out += follow(world, late(registered, without))
            }
            for (index, job) in world.jobs.enumerated() {
                var without = world
                without.jobs.remove(at: index)
                if machine.streams.contains(job.work), !job.isLate {
                    if job.emitted < maxEmissions {
                        var next = world
                        next.jobs[index].emitted += 1
                        out += machine.answers[job.work].flatMap { follow(world, send($0, next)) }
                    }
                    if machine.ends[job.work].isEmpty {
                        // The handler of an endless stream returns, or ends the stream with one of its results.
                        out += follow(world, [without] + replies(of: job).flatMap { send($0, without) })
                    } else {
                        out += machine.ends[job.work].flatMap { follow(world, send($0, without)) }
                    }
                } else {
                    let results = replies(of: job)
                    out += follow(world, results.isEmpty ? [without] : results.flatMap { send($0, without) })
                }
            }
            return out
        }

        private struct Successor {
            let world: World
            let passed: [Int]
            /// What the jobs of the world before became, by place: `nil` for one that ended.
            let jobs: [Int?]
        }

        /// The worlds that follow from `world`.
        private mutating func successors(of world: World) -> [Successor] {
            next(world).map { next in
                // Numbers only tell tasks apart, so give out the lowest ones again.
                var next = next
                var number: [Int: Int] = [:]
                next.jobs.sort { ($0.id, $0.isLate ? 1 : 0) < ($1.id, $1.isLate ? 1 : 0) }
                let jobs = world.jobs.map { job in next.jobs.firstIndex { $0.id == job.id } }
                for index in next.jobs.indices {
                    let old = next.jobs[index].dispatch
                    number[old] = number[old] ?? index
                    next.jobs[index].id = index
                    next.jobs[index].dispatch = number[old] ?? old
                }
                next.count = next.jobs.count
                let passed = next.passed
                next.passed = []
                return Successor(world: next, passed: passed, jobs: jobs)
            }
        }

        /// The steps the machine can take and the states it reaches after them, or `nil` when there are too many.
        mutating func explore() -> Set<Step>? {
            var worlds: Set<World> = [World()]
            var frontier = [World()]
            while let world = frontier.popLast() {
                for next in successors(of: world).map(\.world) where worlds.insert(next).inserted {
                    frontier.append(next)
                }
                if worlds.count > 4000 {
                    return nil
                }
            }
            return steps
        }

        /// Whether the runtime can go on forever without being in `mode`, from the start or, if not `fromStart`, from
        /// some moment on. `nil` when there are too many worlds.
        ///
        /// Forever is fair: a job that can end does not run for all of it. This takes away the worlds from which some
        /// job
        /// cannot get to its end any more, until there is nothing to take away.
        mutating func canAvoid(_ mode: Int, fromStart: Bool) -> Bool? {
            var steps: [World: [Successor]] = [:]
            var frontier = [World()]
            while let world = frontier.popLast() {
                guard steps[world] == nil else { continue }
                let next = successors(of: world)
                steps[world] = next
                frontier += next.map(\.world)
                if isCut || steps.count > 300 { return nil }
            }
            struct Place: Hashable {
                let world: World
                let job: Int
            }
            func canEnd(_ job: Job) -> Bool {
                job.isLate || !machine.streams.contains(job.work) || !machine.ends[job.work].isEmpty
            }
            var left = Set(steps.keys.filter { $0.state.mode != mode })
            dependsOnTasks = !left.isEmpty && left.allSatisfy { $0.jobs.contains(where: canEnd) }
            while true {
                var ending: Set<Place> = []
                var isGrowing = true
                while isGrowing {
                    isGrowing = false
                    for world in left {
                        for job in world.jobs.indices where !ending.contains(Place(world: world, job: job)) {
                            let ends = steps[world, default: []].contains { step in
                                left.contains(step.world) && !step.passed.contains(mode)
                                    && step.jobs[job]
                                    .map { ending.contains(Place(world: step.world, job: $0)) } != false
                            }
                            if ends {
                                ending.insert(Place(world: world, job: job))
                                isGrowing = true
                            }
                        }
                    }
                }
                let kept = left.filter { world in
                    world.jobs.indices.allSatisfy { job in
                        !canEnd(world.jobs[job]) || ending.contains(Place(world: world, job: job))
                    }
                }
                if kept.count == left.count { break }
                left = kept
            }
            return fromStart ? left.contains(World()) : !left.isEmpty
        }
    }

    @Test("Both take the same steps", arguments: Self.seeds)
    func takeTheSameSteps(seed: Int) {
        var random = Generator(state: UInt64(seed) &* 7919)
        // Draw again until the machine is small enough to try everything.
        while true {
            let machine = Machine(using: &random)
            let races = Bool.random(using: &random)
            let silent = Int.random(in: 0..<3, using: &random) == 0
            var runtime = Runtime(machine: machine, races: races, silent: silent)
            guard let steps = runtime.explore() else { continue }
            compare(machine, races: races, silent: silent, steps: steps)
            return
        }
    }

    private func compare(_ machine: Machine, races: Bool, silent: Bool, steps: Set<Step>) {
        let taken = OSAllocatedUnfairLock(initialState: Set<[Machine.State]>())
        let result = machine.verify {
            allow(0).upTo(1)
            allow(1).upTo(1)
            allow(2).upTo(1)
            maxInFlightWork(6)
            maxStreamEmissions(1)
            allowBoundedExploration()
            simulateCancelRaces(races)
            simulateSilentCancellation(silent)
            onEveryTransition("record") { before, _, after in
                taken.withLock { _ = $0.insert([before, after]) }
                return true
            }
        }
        #expect(result.passed)
        // A proof cannot see the running work, so a step that only changes that is not compared. What it leads to is:
        // the state holds every intent.
        let visible = Set(steps.filter { $0.from.state != $0.to.state }.map { [$0.from.state, $0.to.state] })
        #expect(taken.withLock { $0 }.filter { $0[0] != $0[1] } == visible)
    }

    @Test("Both agree on what must happen", arguments: Self.seeds)
    func agreeAboutTime(seed: Int) {
        var random = Generator(state: UInt64(seed) &* 104_729)
        while true {
            var machine = Machine(remembers: false, using: &random)
            // In every other machine the answer must depend on the tasks. Then the mode is the one it starts in.
            let isAboutTasks = !seed.isMultiple(of: 2)
            if isAboutTasks { machine.waitForTasks(using: &random) }
            let races = Bool.random(using: &random)
            let silent = Int.random(in: 0..<3, using: &random) == 0
            let mode = isAboutTasks ? 0 : Int.random(in: 0..<4, using: &random)
            let fromStart = mode != 0 && Bool.random(using: &random)
            var runtime = Runtime(machine: machine, races: races, silent: silent, sendsOnce: false, maxJobs: 4)
            // Not the machines in which nothing can go on without `mode`: most of those hardly do anything.
            guard let canAvoid = runtime.canAvoid(mode, fromStart: fromStart),
                  isAboutTasks ? runtime.dependsOnTasks : !canAvoid || Int.random(in: 0..<4, using: &random) == 0 else { continue }
            let rules = ProofGroup<Machine> {
                allow(0)
                allow(1)
                allow(2)
                maxInFlightWork(4)
                maxStreamEmissions(1)
                simulateCancelRaces(races)
                simulateSilentCancellation(silent)
                if fromStart {
                    eventually("mode") { $0.mode == mode }
                } else {
                    alwaysEventually("mode") { $0.mode == mode }
                }
            }
            let result = machine.verify { rules }
            #expect(result.livenessChecked)
            #expect(result.passed == !canAvoid, "\(result.report)")
            return
        }
    }
}
