import Foundation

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
    private let baseServices: ServiceValues
    private let capturedWorkContext: WorkContextBridge.Runner = ServiceValues.current.workContext.capture()
    private let delegateCapturingReduce: ((inout M.State, M.Intent) -> (work: [M.Work], delegates: [Any]))?
    private let workRunner: (@Sendable (M.Work, IntentSink<M.Intent>) async -> Void)?
    private let mainActorRunner: (@MainActor (M.Work, IntentSink<M.Intent>) async -> Void)?
    private var _delegates: [Any] = []
    private var running: [UUID: RunningEntry] = [:]
    private var waiters: [CheckedContinuation<Void, Never>] = []

    public init(
        _ machine: M,
        clock: (any VerityClock)? = nil,
        exhaustivity: TestExhaustivity = .full,
        stream workRunner: (@Sendable (M.Work, IntentSink<M.Intent>) async -> Void)? = nil
    ) {
        self.machine = machine
        state = machine.initialState
        self.clock = clock ?? ServiceValues.current.clock
        baseServices = ServiceValues.current
        self.exhaustivity = exhaustivity
        delegateCapturingReduce = makeDelegateCapturingReducer(for: machine)
        self.workRunner = workRunner
        mainActorRunner = nil
    }

    /// Convenience initializer for `StateMachine`s using self-describing ``AsyncWork``.
    public init<Operation: Hashable & Sendable>(
        _ machine: M,
        clock: (any VerityClock)? = nil,
        exhaustivity: TestExhaustivity = .full,
        onStream: (@Sendable (Operation, IntentSink<M.Intent>) async -> Void)? = nil,
        onBranch: (@Sendable (Operation) async -> M.Intent?)? = nil,
        run operationHandler: @escaping @Sendable (Operation) async throws -> Void
    ) where M.Work == AsyncWork<Operation, M.Intent> {
        self.machine = machine
        state = machine.initialState
        self.clock = clock ?? ServiceValues.current.clock
        baseServices = ServiceValues.current
        self.exhaustivity = exhaustivity
        delegateCapturingReduce = makeDelegateCapturingReducer(for: machine)
        let reportIssue = ServiceValues.current.runtimeIssue
        mainActorRunner = nil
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
            case .stream, .dynamicStream:
                if let onStream {
                    await onStream(work.operation, sink)
                } else {
                    try? await operationHandler(work.operation)
                }
            case .fireAndForget:
                try? await operationHandler(work.operation)
            case .dynamic:
                if let onBranch {
                    if let chosen = await onBranch(work.operation), !Task.isCancelled {
                        await sink.finish(with: chosen)
                    }
                } else {
                    try? await operationHandler(work.operation)
                    if !Task.isCancelled {
                        reportIssue(
                            "Dynamic work \(work.operation) ran with a run: handler and no onBranch: handler, so it "
                                + "cannot deliver a completion intent; no outcome was delivered."
                        )
                    }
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
        clock: (any VerityClock)? = nil,
        exhaustivity: TestExhaustivity = .full,
        onMainActor: (@MainActor (Operation) async -> M.Intent?)? = nil,
        onStream: (@Sendable (Operation, IntentSink<M.Intent>) async throws -> Void)? = nil,
        execute operationHandler: @escaping @Sendable (Operation) async -> M.Intent?
    ) where M.Work == AsyncWork<Operation, M.Intent> {
        self.machine = machine
        state = machine.initialState
        self.clock = clock ?? ServiceValues.current.clock
        baseServices = ServiceValues.current
        self.exhaustivity = exhaustivity
        delegateCapturingReduce = makeDelegateCapturingReducer(for: machine)
        let runStream: @Sendable (M.Work, StreamCompletion<M.Intent>?, IntentSink<M.Intent>) async
            -> Void = { work, completion, sink in
                if let onStream {
                    do {
                        try await onStream(work.operation, sink)
                        guard !Task.isCancelled, !sink.hasFinished, let completion else { return }
                        switch completion {
                        case .complete(let intent), .throwing(let intent, _):
                            await sink.finish(with: intent)
                        case .branching(let outcomes):
                            if outcomes.count == 1, let only = outcomes.first {
                                await sink.finish(with: only)
                            }
                        }
                    } catch {
                        if !Task.isCancelled, !sink.hasFinished, case .throwing(_, let onFailure)? = completion {
                            await sink.finish(with: onFailure)
                        }
                    }
                } else if let chosen = await operationHandler(work.operation), !Task.isCancelled {
                    await sink.finish(with: chosen)
                }
            }
        let reportIssue = ServiceValues.current.runtimeIssue
        workRunner = { work, sink in
            switch work.kind {
            case .run, .throwing, .branching:
                if let chosen = await operationHandler(work.operation), !Task.isCancelled {
                    if work.autoOutcomes.contains(chosen) {
                        await sink.finish(with: chosen)
                    } else {
                        // Mirrors `ViewModel(execute:)`, which reports the same mismatch at runtime.
                        reportIssue(
                            "execute returned \(chosen) for \(work.operation), which is not one of its declared "
                                + "outcomes \(work.autoOutcomes); it was not delivered."
                        )
                    }
                }
            case .fireAndForget:
                _ = await operationHandler(work.operation)
            case .dynamic:
                if let chosen = await operationHandler(work.operation), !Task.isCancelled {
                    await sink.finish(with: chosen)
                }
            case .stream, .dynamicStream:
                await runStream(work, nil, sink)
            case .finiteStream(_, let completion):
                await runStream(work, completion, sink)
            }
        }
        if let onMainActor {
            mainActorRunner = { work, sink in
                switch work.kind {
                case .run, .throwing, .branching:
                    if let chosen = await onMainActor(work.operation), !Task.isCancelled {
                        if work.autoOutcomes.contains(chosen) {
                            await sink.finish(with: chosen)
                        } else {
                            reportIssue(
                                "execute returned \(chosen) for \(work.operation), which is not one of its "
                                    + "declared outcomes \(work.autoOutcomes); it was not delivered."
                            )
                        }
                    }
                case .fireAndForget:
                    _ = await onMainActor(work.operation)
                case .dynamic:
                    if let chosen = await onMainActor(work.operation), !Task.isCancelled {
                        await sink.finish(with: chosen)
                    }
                case .stream, .dynamicStream:
                    await runStream(work, nil, sink)
                case .finiteStream(_, let completion):
                    await runStream(work, completion, sink)
                }
            }
        } else {
            mainActorRunner = nil
        }
    }

    /// Creates a `TestDriver` directly from an ``ExecutableStateMachine`` using its built-in
    /// `execute`, `stream`, and `executeOnMainActor` methods — override dependencies via `withServices`.
    public convenience init(
        _ machine: M,
        clock: (any VerityClock)? = nil,
        exhaustivity: TestExhaustivity = .full
    ) where M: ExecutableStateMachine {
        self.init(
            machine,
            clock: clock,
            exhaustivity: exhaustivity,
            onMainActor: { op in await machine.executeOnMainActor(op) },
            onStream: { op, sink in try await machine.stream(op, send: sink) },
            execute: { op in await machine.execute(op) }
        )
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
        let spawned: [M.Work]
        if let delegateCapturingReduce {
            let result = delegateCapturingReduce(&state, intent)
            spawned = result.work
            if !result.delegates.isEmpty {
                _delegates.append(contentsOf: result.delegates)
            }
        } else {
            spawned = machine.reduce(&state, intent: intent)
        }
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
        guard workRunner != nil || mainActorRunner != nil else { return }
        let effectiveServices = baseServices.merging(ServiceValues.current)
        for work in works {
            let taskID = UUID()
            let debounce = machine.workMetadata(for: work).debounce
            let executor = machine.executor(for: work)
            let activeClock = clock
            let runner = workRunner
            let mainRunner = mainActorRunner
            let sink = IntentSink<M.Intent> { [weak self] intent in
                await MainActor.run { [weak self] in
                    guard let driver = self, driver.running[taskID] != nil else { return }
                    driver.receivedIntents.append(intent)
                    driver.wakeWaiters()
                }
            }
            let workContext = capturedWorkContext
            let cleanup: @Sendable () async -> Void = { [weak self] in
                await MainActor.run { [weak self] in
                    self?.running.removeValue(forKey: taskID)
                    self?.wakeWaiters()
                }
            }
            let runWork: @Sendable () async -> Void = {
                await workContext {
                    await ServiceValues.$current.withValue(effectiveServices) {
                        if let debounce, debounce > .zero {
                            do {
                                try await activeClock.sleep(for: debounce)
                            } catch {
                                return
                            }
                        }
                        if !Task.isCancelled {
                            if case .mainActor = executor, let mainRunner {
                                await mainRunner(work, sink)
                            } else if let runner {
                                await runner(work, sink)
                            }
                        }
                    }
                }
                await cleanup()
            }
            let task: Task<Void, Never> = switch executor {
            case .background(let priority):
                Self.launchOffMainActor(priority: priority, operation: runWork)
            case .mainActor:
                Task { @MainActor in
                    await runWork()
                }
            }
            running[taskID] = RunningEntry(work: work, task: task)
        }
    }

    private nonisolated static func launchOffMainActor(
        priority: TaskPriority?,
        operation: @escaping @Sendable () async -> Void
    ) -> Task<Void, Never> {
        Task(priority: priority) {
            await operation()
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
        var lines: [String] = []
        collectDiffs(path: "", expected: expected, actual: actual, depth: 0, into: &lines)
        if lines.isEmpty {
            return "  expected: \(expected)\n  actual:   \(actual)"
        }
        return lines.joined(separator: "\n")
    }

    private func collectDiffs(
        path: String,
        expected: Any,
        actual: Any,
        depth: Int,
        into lines: inout [String]
    ) {
        let expStr = "\(expected)"
        let actStr = "\(actual)"
        if expStr == actStr { return }

        let maxDepth = 5
        guard depth < maxDepth else {
            let label = path.isEmpty ? "state" : path
            lines.append("  * \(label): expected \(expStr), got \(actStr)")
            return
        }

        let expMirror = Mirror(reflecting: expected)
        let actMirror = Mirror(reflecting: actual)

        if expMirror.displayStyle == .optional, actMirror.displayStyle == .optional {
            let expSome = expMirror.children.first?.value
            let actSome = actMirror.children.first?.value
            if let expSome, let actSome {
                collectDiffs(path: path, expected: expSome, actual: actSome, depth: depth + 1, into: &lines)
                return
            }
            let label = path.isEmpty ? "state" : path
            lines.append("  * \(label): expected \(expStr), got \(actStr)")
            return
        }

        if expMirror.displayStyle == .struct, actMirror.displayStyle == .struct,
           !expMirror.children.isEmpty, !actMirror.children.isEmpty {
            let expFields = Dictionary(
                uniqueKeysWithValues: expMirror.children.compactMap { child -> (String, Any)? in
                    guard let label = child.label else { return nil }
                    return (label, child.value)
                }
            )
            var matchedAny = false
            for child in actMirror.children {
                guard let label = child.label, let expVal = expFields[label] else { continue }
                matchedAny = true
                let childPath = path.isEmpty ? label : "\(path).\(label)"
                collectDiffs(path: childPath, expected: expVal, actual: child.value, depth: depth + 1, into: &lines)
            }
            if matchedAny { return }
        }

        if expMirror.displayStyle == .collection, actMirror.displayStyle == .collection {
            let expItems = expMirror.children.map(\.value)
            let actItems = actMirror.children.map(\.value)
            let prefix = path.isEmpty ? "state" : path
            if expItems.count != actItems.count {
                lines.append("  * \(prefix).count: expected \(expItems.count), got \(actItems.count)")
            }
            for idx in 0..<min(expItems.count, actItems.count) {
                collectDiffs(
                    path: "\(prefix)[\(idx)]",
                    expected: expItems[idx],
                    actual: actItems[idx],
                    depth: depth + 1,
                    into: &lines
                )
            }
            return
        }

        let label = path.isEmpty ? "state" : path
        lines.append("  * \(label): expected \(expStr), got \(actStr)")
    }
}

public extension TestDriver where M: DelegatingStateMachine {
    /// All delegate events emitted so far (oldest first) that have not yet been consumed by
    /// ``takeDelegates()``, ``clearDelegates()``, or ``expectDelegates(_:)``.
    var delegates: [M.Delegate] {
        _delegates.compactMap { $0 as? M.Delegate }
    }

    /// Returns all accumulated delegate events (oldest first) and clears the buffer.
    @discardableResult
    func takeDelegates() -> [M.Delegate] {
        let taken = delegates
        _delegates.removeAll()
        return taken
    }

    /// Discards all accumulated delegate events without inspecting them.
    func clearDelegates() {
        _delegates.removeAll()
    }

    /// Consumes all accumulated delegate events (as with ``takeDelegates()``) and verifies they
    /// match `expected` in exact order, throwing ``TestDriverFailure`` on mismatch.
    ///
    /// Because the buffer is cleared after checking, consecutive `expectDelegates(_:)` calls
    /// assert only the new delegate events emitted since the previous check.
    func expectDelegates(_ expected: [M.Delegate]) throws {
        let actual = takeDelegates()
        guard actual != expected else { return }
        var lines: [String] = []
        collectDiffs(path: "delegates", expected: expected, actual: actual, depth: 0, into: &lines)
        let detail = lines.isEmpty
            ? "  expected: \(expected)\n  actual:   \(actual)"
            : "  expected: \(expected)\n  actual:   \(actual)\n\(lines.joined(separator: "\n"))"
        throw TestDriverFailure("Delegate mismatch:\n\(detail)")
    }
}
