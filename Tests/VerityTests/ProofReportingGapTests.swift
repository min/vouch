import Foundation
import os
import Testing
import Verity
import VerityTesting

// MARK: - Fixtures

/// The fetch completion corrupts the state, so any proof that explores it must fail.
private struct CorruptingLoadMachine: StateMachine {
    enum Phase: Hashable, Sendable { case idle, loading, corrupt }
    struct State: Hashable, Sendable { var phase = Phase.idle }
    enum Intent: Hashable, Sendable { case load, loaded }
    enum Operation: Hashable, Sendable { case fetch }
    typealias Work = AsyncWork<Operation, Intent>

    let initialState = State()

    func reduce(_ state: inout State, intent: Intent) -> [Work] {
        switch intent {
        case .load:
            guard state.phase == .idle else { return [] }
            state.phase = .loading
            return [.run(.fetch, onComplete: .loaded)]
        case .loaded:
            state.phase = .corrupt
            return []
        }
    }
}

/// The reducer branches on `count`, but `ProofKey` forgets it.
private struct LossyKeyMachine: StateMachine {
    struct State: Equatable, Sendable {
        var count = 0
        var stuck = false
    }

    struct ProofKey: Hashable, Sendable { let stuck: Bool }
    enum Intent: Hashable, Sendable { case tap }

    let initialState = State()

    func proofKey(for state: State) -> ProofKey {
        ProofKey(stuck: state.stuck)
    }

    func reduce(_ state: inout State, intent _: Intent) -> [Never] {
        state.count += 1
        if state.count == 3 { state.stuck = true }
        return []
    }
}

/// Same shape, with a key that keeps everything the reducer reads.
private struct FaithfulKeyMachine: StateMachine {
    struct State: Equatable, Sendable {
        var isOn = false
    }

    struct ProofKey: Hashable, Sendable { let isOn: Bool }
    enum Intent: Hashable, Sendable { case toggle }

    let initialState = State()

    func proofKey(for state: State) -> ProofKey {
        ProofKey(isOn: state.isOn)
    }

    func reduce(_ state: inout State, intent _: Intent) -> [Never] {
        state.isOn.toggle()
        return []
    }
}

private struct ReplyMachine: StateMachine {
    struct State: Hashable, Sendable {
        var streaming = false
    }

    enum Intent: Hashable, Sendable { case start, chunk, ok, failed }
    enum Operation: Hashable, Sendable { case reply }
    typealias Work = AsyncWork<Operation, Intent>

    let initialState = State()

    func reduce(_ state: inout State, intent: Intent) -> [Work] {
        switch intent {
        case .start:
            guard !state.streaming else { return [] }
            state.streaming = true
            return [.stream(.reply, emits: [.chunk], onFinish: [.ok, .failed])]
        case .chunk:
            return []
        case .ok, .failed:
            state.streaming = false
            return []
        }
    }
}

private struct ReplyError: Error {}

/// A finite stream that declares a single, non-failable completion.
private struct InfallibleReplyMachine: StateMachine {
    struct State: Hashable, Sendable {
        var streaming = false
    }

    enum Intent: Hashable, Sendable { case start, chunk, done }
    enum Operation: Hashable, Sendable { case reply }
    typealias Work = AsyncWork<Operation, Intent>

    let initialState = State()

    func reduce(_ state: inout State, intent: Intent) -> [Work] {
        switch intent {
        case .start:
            state.streaming = true
            return [.stream(.reply, emits: [.chunk], onComplete: .done)]
        case .chunk:
            return []
        case .done:
            state.streaming = false
            return []
        }
    }
}

/// Work that declares no outcomes: the runtime delivers whatever its handler returns.
private struct DynamicLoadMachine: StateMachine {
    struct State: Hashable, Sendable {
        var loading = false
        var corrupt = false
    }

    enum Intent: Hashable, Sendable { case load, loaded, corrupted }
    enum Operation: Hashable, Sendable { case fetch }
    typealias Work = AsyncWork<Operation, Intent>

    let initialState = State()

    func reduce(_ state: inout State, intent: Intent) -> [Work] {
        switch intent {
        case .load:
            guard !state.loading else { return [] }
            state.loading = true
            return [.dynamic(.fetch)]
        case .loaded:
            state.loading = false
            return []
        case .corrupted:
            state.corrupt = true
            return []
        }
    }
}

/// A child whose `shouldCancel` reads the kind of the work it is asked about.
private struct KindReadingChild: ExecutableStateMachine {
    struct State: Hashable, Sendable {}
    enum Intent: Hashable, Sendable { case stop }
    enum Operation: Hashable, Sendable { case log }

    let initialState = State()

    func reduce(_: inout State, intent _: Intent) -> [AsyncWork<Operation, Intent>] {
        []
    }

    func shouldCancel(_ work: AsyncWork<Operation, Intent>, on _: Intent, state _: State) -> Bool {
        if case .fireAndForget = work.kind { return true }
        return false
    }

    func execute(_: Operation) async -> Intent? {
        nil
    }
}

@MainActor
private func collectingIssues<R>(_ build: () -> R) -> (R, OSAllocatedUnfairLock<[String]>) {
    let issues = OSAllocatedUnfairLock(initialState: [String]())
    let value = withServices { services in
        services.runtimeIssue = RuntimeIssueReporter { message in issues.withLock { $0.append(message) } }
    } operation: {
        build()
    }
    return (value, issues)
}

// MARK: - Tests

@Suite("Proof reporting and runtime conformance gaps")
struct ProofReportingGapTests {
    @Test("A sliced proof says so: ignoreWork / sliceWork mark the result and the report")
    func slicedProofIsMarked() {
        let full = CorruptingLoadMachine().verify {
            allow(.load)
            never("corrupt", \.phase == .corrupt)
        }
        #expect(!full.passed)

        let ignored = CorruptingLoadMachine().verify {
            allow(.load)
            ignoreWork(.fetch)
            never("corrupt", \.phase == .corrupt)
        }
        #expect(ignored.passed)
        #expect(ignored.boundsHit.contains(.workOutcomesSliced))
        #expect(!ignored.isExhaustive)
        #expect(ignored.truncatingBounds.isEmpty)
        #expect(ignored.report.contains("sliceWork / ignoreWork"))

        let sliced = CorruptingLoadMachine().verify {
            allow(.load)
            sliceWork { (_: CorruptingLoadMachine.Operation) in [] }
        }
        #expect(sliced.boundsHit.contains(.workOutcomesSliced))

        let terminal = ReplyMachine().verify {
            allow(.start).upTo(1)
            sliceTerminalWork { _ in [.ok] }
        }
        #expect(terminal.boundsHit.contains(.workOutcomesSliced))

        let unsliced = ReplyMachine().verify {
            allow(.start).upTo(1)
        }
        #expect(!unsliced.boundsHit.contains(.workOutcomesSliced))
        #expect(!unsliced.report.contains("sliceWork"))
    }

    @Test("A ProofKey that merges differing states is reported; a faithful key is not")
    func lossyProofKeyIsReported() {
        let lossy = LossyKeyMachine().verify {
            allow(.tap)
            never("stuck", \.stuck)
        }
        // The pass is wrong (the key hides `count`), which is exactly why the report must flag it.
        #expect(lossy.passed)
        #expect(lossy.projectedStatesMerged > 0)
        #expect(lossy.report.contains("custom ProofKey"))

        let faithful = FaithfulKeyMachine().verify {
            allow(.toggle)
        }
        #expect(faithful.passed)
        #expect(faithful.projectedStatesMerged == 0)
        #expect(!faithful.report.contains("custom ProofKey"))

        let plain = CorruptingLoadMachine().verify {
            allow(.load)
        }
        #expect(plain.projectedStatesMerged == 0)
    }

    @Test("A finite stream that ends without a terminal outcome reports an issue")
    @MainActor
    func finiteStreamWithoutTerminalOutcomeReports() async {
        let (viewModel, issues) = collectingIssues {
            ViewModel(
                ReplyMachine(),
                onStream: { _, sink in await sink(.chunk) },
                execute: { _ -> ReplyMachine.Intent? in nil }
            )
        }
        await viewModel.send(.start).wait()
        #expect(viewModel.state.streaming)
        #expect(issues.withLock { $0 }.contains { $0.contains("ended without calling finish(with:)") })

        let (legacy, legacyIssues) = collectingIssues {
            ViewModel(ReplyMachine(), onStream: { _, sink in await sink(.chunk) }, run: { _ in })
        }
        await legacy.send(.start).wait()
        #expect(legacyIssues.withLock { $0 }.contains { $0.contains("ended without calling finish(with:)") })
    }

    @Test("A finite stream that finishes explicitly reports nothing")
    @MainActor
    func finiteStreamThatFinishesIsQuiet() async {
        let (viewModel, issues) = collectingIssues {
            ViewModel(
                ReplyMachine(),
                onStream: { _, sink in
                    await sink(.chunk)
                    await sink.finish(with: .ok)
                },
                execute: { _ -> ReplyMachine.Intent? in nil }
            )
        }
        await viewModel.send(.start).wait()
        #expect(!viewModel.state.streaming)
        #expect(issues.withLock { $0 }.isEmpty)
    }

    @Test("A finite stream that throws without a declared failure outcome reports an issue")
    @MainActor
    func finiteStreamThrowingWithoutFailureOutcomeReports() async {
        let (viewModel, issues) = collectingIssues {
            ViewModel(
                InfallibleReplyMachine(),
                onStream: { _, _ in throw ReplyError() },
                execute: { _ -> InfallibleReplyMachine.Intent? in nil }
            )
        }
        await viewModel.send(.start).wait()
        #expect(viewModel.state.streaming)
        #expect(issues.withLock { $0 }.contains { $0.contains("declares no failure outcome") })
    }

    @Test("execute: returning nil for single-shot work reports an issue")
    @MainActor
    func executeReturningNilReports() async {
        let (viewModel, issues) = collectingIssues {
            ViewModel(CorruptingLoadMachine(), execute: { _ -> CorruptingLoadMachine.Intent? in nil })
        }
        await viewModel.send(.load).wait()
        #expect(viewModel.state.phase == .loading)
        #expect(issues.withLock { $0 }.contains { $0.contains("execute returned nil") })
    }

    @Test("TestDriver(execute:) reports an undeclared outcome instead of dropping it silently")
    @MainActor
    func driverReportsUndeclaredOutcome() async throws {
        let (driver, issues) = collectingIssues {
            TestDriver(
                CorruptingLoadMachine(),
                exhaustivity: .off,
                execute: { _ -> CorruptingLoadMachine.Intent? in .load }
            )
        }
        try await driver.send(.load)
        try await driver.finish()
        #expect(issues.withLock { $0 }.contains { $0.contains("not one of its declared") })
    }

    @Test("A proof that supplies the outcomes of dynamic work is marked, whichever rule supplies them")
    func assumedDynamicOutcomesAreMarked() {
        let viaOnWork = DynamicLoadMachine().verify {
            allow(.load).upTo(1)
            onWork { _ in [.loaded] }
            never("corrupt") { $0.corrupt }
        }
        #expect(viaOnWork.passed)
        #expect(viaOnWork.boundsHit.contains(.dynamicWorkOutcomesAssumed))
        #expect(!viaOnWork.isExhaustive)
        #expect(viaOnWork.truncatingBounds.isEmpty)
        #expect(viaOnWork.report.contains(".dynamic / .dynamicStream"))

        let viaSlice = DynamicLoadMachine().verify {
            allow(.load).upTo(1)
            sliceWork { (_: DynamicLoadMachine.Operation) -> [DynamicLoadMachine.Intent]? in [.loaded] }
        }
        #expect(viaSlice.boundsHit.contains(.dynamicWorkOutcomesAssumed))

        // Work with declared outcomes is unaffected by the new marker.
        let declared = CorruptingLoadMachine().verify {
            allow(.load)
            onWork { _ in [.loaded] }
        }
        #expect(!declared.boundsHit.contains(.dynamicWorkOutcomesAssumed))
    }

    @Test("Dynamic work run with a run: handler and no onBranch: reports an issue")
    @MainActor
    func dynamicWorkWithoutAnOutcomeSourceReports() async throws {
        let (viewModel, issues) = collectingIssues {
            ViewModel(DynamicLoadMachine(), run: { _ in })
        }
        await viewModel.send(.load).wait()
        #expect(viewModel.state.loading)
        #expect(issues.withLock { $0 }.contains { $0.contains("no onBranch: handler") })

        let (branching, quiet) = collectingIssues {
            ViewModel(DynamicLoadMachine(), onBranch: { _ in .loaded }, run: { _ in })
        }
        await branching.send(.load).wait()
        #expect(!branching.state.loading)
        #expect(quiet.withLock { $0 }.isEmpty)

        let (driver, driverIssues) = collectingIssues {
            TestDriver(DynamicLoadMachine(), exhaustivity: .off, run: { _ in })
        }
        try await driver.send(.load)
        try await driver.finish()
        #expect(driverIssues.withLock { $0 }.contains { $0.contains("no onBranch: handler") })
    }

    @Test("shouldCancelMapped keeps fire-and-forget work fire-and-forget for the child")
    func shouldCancelMappedKeepsFireAndForget() {
        let child = KindReadingChild()
        let fireAndForget = AsyncWork<String, String>.fireAndForget("log")
        let single = AsyncWork<String, String>.run("log", onComplete: "done")
        #expect(child.shouldCancelMapped(fireAndForget, childOperation: .log, on: .stop, state: .init()))
        #expect(!child.shouldCancelMapped(single, childOperation: .log, on: .stop, state: .init()))
    }
}
