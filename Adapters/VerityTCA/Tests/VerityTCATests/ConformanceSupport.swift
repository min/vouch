import Foundation
import os
import Verity

// MARK: - A machine that exercises every runtime rule

/// Search + live feed + save, chosen to cover: cancel groups that supersede, `shouldCancel` on the
/// post-reduce state, `cancellationIntent`, an unbounded-emission finite stream with two terminal
/// outcomes, identical work in flight more than once, and work started by another work's outcome.
struct KitchenSinkMachine: StateMachine {
    struct State: Hashable, Sendable {
        var query = 0
        var results: Int?
        var isSearching = false
        var isLive = false
        var ticks = 0
        var savesInFlight = 0
        var saved = 0
        var failures = 0
        var cancellations = 0
    }

    enum Intent: Hashable, Sendable {
        case search(Int)
        case results(Int)
        case searchFailed(Int)
        case searchCancelled
        case startLive
        case stopLive
        case tick
        case liveEnded(ok: Bool)
        case save
        case saveDone
        case saveFailed
        case reset
    }

    enum Operation: Hashable, Sendable {
        case search(Int)
        case live
        case save
    }

    typealias Work = AsyncWork<Operation, Intent>

    static let userIntents: [Intent] = [
        .search(0), .search(1), .search(2), .startLive, .stopLive, .save, .reset,
    ]

    let initialState = State()

    func reduce(_ state: inout State, intent: Intent) -> [Work] {
        switch intent {
        case .search(let query):
            state.query = query
            state.isSearching = true
            return [
                .throwing(
                    .search(query),
                    onSuccess: .results(query),
                    onFailure: .searchFailed(query),
                    cancelGroup: "search",
                    cancelsPrevious: true
                ),
            ]
        case .results(let query):
            state.isSearching = false
            state.results = query
            // A result for query 2 is auto-saved: work started by another work's outcome.
            guard query == 2 else { return [] }
            state.savesInFlight += 1
            return [.throwing(.save, onSuccess: .saveDone, onFailure: .saveFailed)]
        case .searchFailed:
            state.isSearching = false
            state.failures += 1
            return []
        case .searchCancelled:
            state.isSearching = false
            state.cancellations += 1
            return []
        case .startLive:
            guard !state.isLive else { return [] }
            state.isLive = true
            return [.stream(.live, emits: [.tick], onFinish: [.liveEnded(ok: true), .liveEnded(ok: false)])]
        case .stopLive:
            state.isLive = false
            return []
        case .tick:
            state.ticks += 1
            return []
        case .liveEnded(let ok):
            state.isLive = false
            if !ok { state.failures += 1 }
            return []
        case .save:
            // No cancel group: several identical saves can be in flight at once.
            state.savesInFlight += 1
            return [.throwing(.save, onSuccess: .saveDone, onFailure: .saveFailed)]
        case .saveDone:
            state.savesInFlight -= 1
            state.saved += 1
            return []
        case .saveFailed:
            state.savesInFlight -= 1
            state.failures += 1
            return []
        case .reset:
            state = State()
            return []
        }
    }

    func shouldCancel(_ work: Work, on intent: Intent, state: State) -> Bool {
        switch (work.operation, intent) {
        case (_, .reset): true
        // Evaluated on the post-reduce state: `.stopLive` has already cleared `isLive`.
        case (.live, _): !state.isLive
        default: false
        }
    }

    func cancellationIntent(for intent: Intent) -> Intent? {
        if case .search = intent { return .searchCancelled }
        return nil
    }
}

// MARK: - Reference model

/// The runtime rules written once, as plainly as possible. Both runtimes are compared against it
/// after every event.
struct ReferenceModel<M: StateMachine> {
    struct Entry: Equatable {
        let work: M.Work
        let origin: M.Intent
    }

    let machine: M
    var state: M.State
    var inFlight: [Entry] = []

    init(_ machine: M) {
        self.machine = machine
        state = machine.initialState
    }

    var workCounts: [M.Work: Int] {
        inFlight.reduce(into: [:]) { $0[$1.work, default: 0] += 1 }
    }

    mutating func dispatch(_ intent: M.Intent) {
        let spawned = machine.reduce(&state, intent: intent)
        let superseded = Set(
            spawned.compactMap { item -> String? in
                let metadata = machine.workMetadata(for: item)
                return metadata.cancelsPreviousInGroup ? metadata.cancelGroup : nil
            }
        )
        let reduced = state
        inFlight.removeAll { [machine] entry in
            if machine.shouldCancel(entry.work, on: intent, state: reduced) { return true }
            guard let group = machine.workMetadata(for: entry.work).cancelGroup else { return false }
            return superseded.contains(group)
        }
        inFlight += spawned.map { Entry(work: $0, origin: intent) }
    }

    /// The oldest in-flight instance of `work` sends `intent` and stays in flight.
    mutating func emit(_ work: M.Work, _ intent: M.Intent) {
        guard inFlight.contains(where: { $0.work == work }) else { return }
        dispatch(intent)
    }

    /// The oldest in-flight instance of `work` ends with `intent`.
    mutating func finish(_ work: M.Work, _ intent: M.Intent) {
        guard let index = inFlight.firstIndex(where: { $0.work == work }) else { return }
        inFlight.remove(at: index)
        dispatch(intent)
    }

    mutating func cancel(_ origin: M.Intent) {
        guard inFlight.contains(where: { $0.origin == origin }) else { return }
        inFlight.removeAll { $0.origin == origin }
        if let cancelIntent = machine.cancellationIntent(for: origin) {
            dispatch(cancelIntent)
        }
    }

    mutating func cancelAll() {
        inFlight.removeAll()
    }
}

// MARK: - Controllable work

/// A work handler the test drives by hand: each launched work item parks until the test makes it emit
/// or finish, or until the runtime cancels it.
final class WorkController<Work: Hashable & Sendable, Intent: Sendable>: Sendable {
    private struct Parked: Sendable {
        let serial: Int
        let work: Work
        let sink: IntentSink<Intent>
        let resume: CheckedContinuation<Void, Never>
    }

    private struct Storage: Sendable {
        var nextSerial = 0
        var parked: [Parked] = []
        var cancelledBeforeParking: Set<Int> = []
    }

    private let storage = OSAllocatedUnfairLock(initialState: Storage())

    /// The handler to give a runtime.
    func run(_ work: Work, _ sink: IntentSink<Intent>) async {
        let serial = storage.withLock { state -> Int in
            state.nextSerial += 1
            return state.nextSerial
        }
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let alreadyCancelled = storage.withLock { state -> Bool in
                    if state.cancelledBeforeParking.remove(serial) != nil { return true }
                    state.parked.append(Parked(serial: serial, work: work, sink: sink, resume: continuation))
                    return false
                }
                if alreadyCancelled { continuation.resume() }
            }
        } onCancel: {
            let parked = storage.withLock { state -> Parked? in
                guard let index = state.parked.firstIndex(where: { $0.serial == serial }) else {
                    state.cancelledBeforeParking.insert(serial)
                    return nil
                }
                return state.parked.remove(at: index)
            }
            parked?.resume.resume()
        }
    }

    /// How many instances of each work value are parked.
    var workCounts: [Work: Int] {
        storage.withLock { state in
            state.parked.reduce(into: [:]) { $0[$1.work, default: 0] += 1 }
        }
    }

    /// The oldest parked instance of `work` sends `intent` and stays parked.
    func emit(_ work: Work, _ intent: Intent) async {
        let sink = storage.withLock { state in state.parked.first { $0.work == work }?.sink }
        await sink?(intent)
    }

    /// The oldest parked instance of `work` delivers `intent` as its final intent and returns.
    func finish(_ work: Work, _ intent: Intent) async {
        let parked = storage.withLock { state -> Parked? in
            guard let index = state.parked.firstIndex(where: { $0.work == work }) else { return nil }
            return state.parked.remove(at: index)
        }
        guard let parked else { return }
        await parked.sink.finish(with: intent)
        parked.resume.resume()
    }
}

// MARK: - Deterministic randomness

struct SplitMix64: RandomNumberGenerator {
    var state: UInt64

    init(seed: UInt64) {
        state = seed
    }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var mixed = state
        mixed = (mixed ^ (mixed >> 30)) &* 0xBF58_476D_1CE4_E5B9
        mixed = (mixed ^ (mixed >> 27)) &* 0x94D0_49BB_1331_11EB
        return mixed ^ (mixed >> 31)
    }
}
