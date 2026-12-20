import Foundation
@_exported import Verity

/// Error thrown by ``TestDriver`` when a scripted scenario expectation fails.
public struct TestDriverFailure: Error, CustomStringConvertible, Sendable {
    public let message: String

    public init(_ message: String) {
        self.message = message
    }

    public var description: String {
        message
    }
}

/// Controls whether ``TestDriver`` enforces exhaustive assertions on every state mutation and received intent.
public enum TestExhaustivity: Sendable, Equatable {
    /// Default TCA-style strict mode: every state change must be asserted in `send`/`receive`,
    /// and `finish()` fails if any unasserted intents remain.
    case full
    /// Non-exhaustive mode: only runs `assert` closures you provide, and `finish()` drains remaining intents.
    case off
}

/// Deterministic, step-by-step scenario test harness complementing Verity's exhaustive `.verify { ... }` proofs.
///
/// Mirrors TCA's `TestStore` ergonomics: assert exact state mutations on every `send(_:)` and
/// `receive(_:)`, verify spawned work & cancellations, and call `finish()` to ensure no unexpected
/// async intents or leaked in-flight tasks remain.
///
/// ```swift
/// let driver = TestDriver(DashboardMachine()) { op in ... }
/// try await driver.send(.refresh) {
///     $0.phase = .loading
///     $0.generation = 1
/// }
/// try await driver.receive(.fetchSucceeded(generation: 1)) {
///     $0.phase = .loaded
/// }
/// try await driver.finish()
/// ```
@MainActor
public final class TestDriver<M: StateMachine> {
    private struct RunningEntry {
        let work: M.Work
        let task: Task<Void, Never>
    }

    public private(set) var state: M.State
    public private(set) var receivedIntents: [M.Intent] = []
    public var exhaustivity: TestExhaustivity

    private let machine: M
    private let clock: any VerityClock
    private let workRunner: (@Sendable (M.Work, IntentSink<M.Intent>) async -> Void)?
    private var running: [UUID: RunningEntry] = [:]
    private var waiters: [CheckedContinuation<Void, Never>] = []

    public init(
        _ machine: M,
        clock: any VerityClock = ImmediateClock(),
        exhaustivity: TestExhaustivity = .full,
        stream workRunner: (@Sendable (M.Work, IntentSink<M.Intent>) async -> Void)? = nil
    ) {
        self.machine = machine
        state = machine.initialState
        self.clock = clock
        self.exhaustivity = exhaustivity
        self.workRunner = workRunner
    }

    /// Convenience initializer for `StateMachine`s using self-describing ``AsyncWork``.
    public init<Operation: Hashable & Sendable>(
        _ machine: M,
        clock: any VerityClock = ImmediateClock(),
        exhaustivity: TestExhaustivity = .full,
        onStream: (@Sendable (Operation, IntentSink<M.Intent>) async -> Void)? = nil,
        onBranch: (@Sendable (Operation) async -> M.Intent?)? = nil,
        run operationHandler: @escaping @Sendable (Operation) async throws -> Void
    ) where M.Work == AsyncWork<Operation, M.Intent> {
        self.machine = machine
        state = machine.initialState
        self.clock = clock
        self.exhaustivity = exhaustivity
        workRunner = { work, sink in
            switch work.kind {
            case .run(let onComplete):
                try? await operationHandler(work.operation)
                if !Task.isCancelled {
                    await sink(onComplete)
                }
            case .throwing(let onSuccess, let onFailure):
                do {
                    try await operationHandler(work.operation)
                    if !Task.isCancelled {
                        await sink(onSuccess)
                    }
                } catch {
                    if !Task.isCancelled {
                        await sink(onFailure)
                    }
                }
            case .branching(let outcomes):
                // Mirrors `ViewModel`: `onBranch` chooses the outcome; without it only single-outcome
                // work can deliver, because there is nothing to choose between.
                if let onBranch {
                    if let chosen = await onBranch(work.operation), outcomes.contains(chosen), !Task.isCancelled {
                        await sink(chosen)
                    }
                } else {
                    try? await operationHandler(work.operation)
                    if !Task.isCancelled, outcomes.count == 1, let only = outcomes.first {
                        await sink(only)
                    }
                }
            case .stream:
                if let onStream {
                    await onStream(work.operation, sink)
                } else {
                    try? await operationHandler(work.operation)
                }
            case .finiteStream(_, let completion):
                if let onStream {
                    await onStream(work.operation, sink)
                    if !Task.isCancelled {
                        switch completion {
                        case .complete(let intent), .throwing(let intent, _):
                            await sink.finish(with: intent)
                        case .branching(let outcomes):
                            if outcomes.count == 1, let only = outcomes.first {
                                await sink.finish(with: only)
                            }
                        }
                    }
                } else {
                    switch completion {
                    case .complete(let intent):
                        try? await operationHandler(work.operation)
                        await sink.finish(with: intent)
                    case .throwing(let onSuccess, let onFailure):
                        do {
                            try await operationHandler(work.operation)
                            await sink.finish(with: onSuccess)
                        } catch {
                            await sink.finish(with: onFailure)
                        }
                    case .branching(let outcomes):
                        try? await operationHandler(work.operation)
                        if outcomes.count == 1, let only = outcomes.first {
                            await sink.finish(with: only)
                        }
                    }
                }
            }
        }
    }

    /// Convenience initializer for `StateMachine`s using ``AsyncWork`` where operations return their
    /// concrete completion `Intent` (such as carrying runtime data inside ``ProofIgnored``).
    public init<Operation: Hashable & Sendable>(
        _ machine: M,
        clock: any VerityClock = ImmediateClock(),
        exhaustivity: TestExhaustivity = .full,
        onStream: (@Sendable (Operation, IntentSink<M.Intent>) async throws -> Void)? = nil,
        execute operationHandler: @escaping @Sendable (Operation) async -> M.Intent?
    ) where M.Work == AsyncWork<Operation, M.Intent> {
        self.machine = machine
        state = machine.initialState
        self.clock = clock
        self.exhaustivity = exhaustivity
        workRunner = { work, sink in
            switch work.kind {
            case .run, .throwing, .branching:
                if let chosen = await operationHandler(work.operation),
                   work.autoOutcomes.contains(chosen),
                   !Task.isCancelled {
                    await sink.finish(with: chosen)
                }
            case .stream:
                if let onStream {
                    try? await onStream(work.operation, sink)
                } else if let chosen = await operationHandler(work.operation), !Task.isCancelled {
                    await sink.finish(with: chosen)
                }
            case .finiteStream(_, let completion):
                if let onStream {
                    do {
                        try await onStream(work.operation, sink)
                        if !Task.isCancelled {
                            switch completion {
                            case .complete(let intent), .throwing(let intent, _):
                                await sink.finish(with: intent)
                            case .branching(let outcomes):
                                if outcomes.count == 1, let only = outcomes.first {
                                    await sink.finish(with: only)
                                }
                            }
                        }
                    } catch {
                        if !Task.isCancelled, case .throwing(_, let onFailure) = completion {
                            await sink.finish(with: onFailure)
                        }
                    }
                } else if let chosen = await operationHandler(work.operation), !Task.isCancelled {
                    await sink.finish(with: chosen)
                }
            }
        }
    }

    /// Currently active in-flight work items.
    public var inFlightWork: Set<M.Work> {
        Set(running.values.map(\.work))
    }

    /// Dispatches `intent` through `machine.reduce`, launches any spawned work, and asserts that the
    /// resulting state matches `assertChanges` applied to the pre-dispatch state.
    public func send(
        _ intent: M.Intent,
        assert assertChanges: ((inout M.State) -> Void)? = nil
    ) async throws {
        var expected = state
        assertChanges?(&expected)

        let spawned = applyReduce(intent)
        if exhaustivity == .full || assertChanges != nil, state != expected {
            throw TestDriverFailure(
                "State mismatch after send(\(intent)):\n\(formatDiff(expected: expected, actual: state))"
            )
        }
        launchAll(spawned)
    }

    /// Waits for the next async intent delivered by in-flight work, verifies it equals `expectedIntent`,
    /// reduces it, and asserts the resulting state matches `assertChanges`.
    public func receive(
        _ expectedIntent: M.Intent,
        timeout: Duration = .seconds(2),
        assert assertChanges: ((inout M.State) -> Void)? = nil
    ) async throws {
        let actualIntent = try await popNextReceivedIntent(timeout: timeout)
        guard actualIntent == expectedIntent else {
            throw TestDriverFailure(
                "Received unexpected intent:\n  expected: \(expectedIntent)\n  actual:   \(actualIntent)"
            )
        }

        var expected = state
        assertChanges?(&expected)

        let spawned = applyReduce(actualIntent)
        if exhaustivity == .full || assertChanges != nil, state != expected {
            throw TestDriverFailure(
                "State mismatch after receive(\(actualIntent)):\n\(formatDiff(expected: expected, actual: state))"
            )
        }
        launchAll(spawned)
    }

    /// Waits for the next async intent matching `lens` (e.g. from `@CaseLenses`), reduces it, asserts
    /// state changes, and returns the extracted associated payload.
    @discardableResult
    public func receive<Payload>(
        case lens: CaseLens<M.Intent, Payload>,
        timeout: Duration = .seconds(2),
        assert assertChanges: ((inout M.State) -> Void)? = nil
    ) async throws -> Payload {
        let actualIntent = try await popNextReceivedIntent(timeout: timeout)
        guard let payload = lens.extract(actualIntent) else {
            throw TestDriverFailure(
                "Received intent did not match expected case lens:\n  actual: \(actualIntent)"
            )
        }

        var expected = state
        assertChanges?(&expected)

        let spawned = applyReduce(actualIntent)
        if exhaustivity == .full || assertChanges != nil, state != expected {
            throw TestDriverFailure(
                "State mismatch after receive(\(actualIntent)):\n\(formatDiff(expected: expected, actual: state))"
            )
        }
        launchAll(spawned)
        return payload
    }

    /// Skips remaining work by cancelling all in-flight tasks.
    public func cancelAllWork() async {
        let tasks = Array(running.values.map(\.task))
        for entry in running.values {
            entry.task.cancel()
        }
        running.removeAll()
        for task in tasks {
            await task.value
        }
    }

    /// Waits for active work to finish and asserts that NO unasserted intents or leaked tasks remain
    /// (in `.off` exhaustivity mode, drains any remaining intents without failing).
    public func finish(timeout: Duration = .seconds(2)) async throws {
        let deadline = ContinuousClock.now + timeout
        while !running.isEmpty, ContinuousClock.now < deadline {
            if exhaustivity == .full, !receivedIntents.isEmpty { break }
            await Task.yield()
            try? await Task.sleep(for: .milliseconds(2))
        }
        if exhaustivity == .off {
            while !receivedIntents.isEmpty {
                let next = receivedIntents.removeFirst()
                let spawned = applyReduce(next)
                launchAll(spawned)
            }
            return
        }
        if !receivedIntents.isEmpty {
            let pending = receivedIntents.map { "\($0)" }.joined(separator: ", ")
            throw TestDriverFailure("Unasserted received intents remaining at finish(): [\(pending)]")
        }
        if !running.isEmpty {
            let active = inFlightWork.map { "\($0)" }.sorted().joined(separator: ", ")
            throw TestDriverFailure("In-flight work still running at finish(): [\(active)]")
        }
    }

    // MARK: - Internal Helpers

    private func applyReduce(_ intent: M.Intent) -> [M.Work] {
        let spawned = machine.reduce(&state, intent: intent)
        let toCancel = running.compactMap { id, entry -> UUID? in
            if machine.shouldCancel(entry.work, on: intent, state: state)
                || shouldCancelByGroup(existing: entry.work, spawned: spawned) {
                return id
            }
            return nil
        }
        for id in toCancel {
            running.removeValue(forKey: id)?.task.cancel()
        }
        return spawned
    }

    private func shouldCancelByGroup(existing: M.Work, spawned: [M.Work]) -> Bool {
        guard let group = machine.workMetadata(for: existing).cancelGroup else { return false }
        return spawned.contains { newWork in
            let metadata = machine.workMetadata(for: newWork)
            return metadata.cancelsPreviousInGroup && metadata.cancelGroup == group
        }
    }

    private func launchAll(_ works: [M.Work]) {
        guard let runner = workRunner else { return }
        for work in works {
            let taskID = UUID()
            let debounce = machine.workMetadata(for: work).debounce
            let activeClock = clock
            let sink = IntentSink<M.Intent> { [weak self] intent in
                await MainActor.run { [weak self] in
                    guard let driver = self, driver.running[taskID] != nil else { return }
                    driver.receivedIntents.append(intent)
                    driver.wakeWaiters()
                }
            }
            let task = Task {
                if let debounce, debounce > .zero {
                    do {
                        try await activeClock.sleep(for: debounce)
                    } catch {
                        await MainActor.run { [weak self] in
                            self?.running.removeValue(forKey: taskID)
                            self?.wakeWaiters()
                        }
                        return
                    }
                }
                if !Task.isCancelled {
                    await runner(work, sink)
                }
                await MainActor.run { [weak self] in
                    self?.running.removeValue(forKey: taskID)
                    self?.wakeWaiters()
                }
            }
            running[taskID] = RunningEntry(work: work, task: task)
        }
    }

    private func popNextReceivedIntent(timeout: Duration) async throws -> M.Intent {
        let deadline = ContinuousClock.now + timeout
        while receivedIntents.isEmpty {
            if running.isEmpty {
                throw TestDriverFailure("Expected to receive an intent, but no work is in flight and queue is empty.")
            }
            if ContinuousClock.now >= deadline {
                throw TestDriverFailure("Timed out waiting to receive an intent.")
            }
            await waitForActivity(until: deadline)
        }
        return receivedIntents.removeFirst()
    }

    private func waitForActivity(until deadline: ContinuousClock.Instant) async {
        let remaining = ContinuousClock.now.duration(to: deadline)
        let slice = remaining > .zero ? min(remaining, .milliseconds(50)) : .zero
        let timer = Task { @MainActor [weak self] in
            if slice > .zero {
                try? await Task.sleep(for: slice)
            }
            self?.wakeWaiters()
        }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
        timer.cancel()
    }

    private func wakeWaiters() {
        let pending = waiters
        waiters.removeAll()
        for cont in pending {
            cont.resume()
        }
    }

    private func formatDiff(expected: M.State, actual: M.State) -> String {
        let expFields = reflectFields(expected)
        let actFields = reflectFields(actual)
        guard let expFields, let actFields else {
            return "  expected: \(expected)\n  actual:   \(actual)"
        }
        let expMap = Dictionary(uniqueKeysWithValues: expFields)
        var lines: [String] = []
        for (name, actVal) in actFields {
            let expVal = expMap[name] ?? "<missing>"
            if expVal != actVal {
                lines.append("  * \(name): expected \(expVal), got \(actVal)")
            }
        }
        if lines.isEmpty {
            return "  expected: \(expected)\n  actual:   \(actual)"
        }
        return lines.joined(separator: "\n")
    }

    private func reflectFields(_ value: M.State) -> [(String, String)]? {
        let mirror = Mirror(reflecting: value)
        guard mirror.displayStyle == .struct, !mirror.children.isEmpty else { return nil }
        var out: [(String, String)] = []
        for child in mirror.children {
            if child.value is ProofIgnoredProtocol { continue }
            guard let label = child.label else { continue }
            out.append((label, "\(child.value)"))
        }
        return out.isEmpty ? nil : out
    }
}
