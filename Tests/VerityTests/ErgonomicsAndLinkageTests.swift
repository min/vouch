import Foundation
import Testing
@testable import Verity
import VerityTesting

private enum ProbeTaskLocal {
    @TaskLocal static var tag = "default"
}

private nonisolated func isOnMainThread() -> Bool {
    Thread.isMainThread
}

// MARK: - Fire-and-Forget & Dynamic Work

private struct DynamicWorkMachine: ExecutableStateMachine {
    struct State: Hashable, Sendable {
        var value = ""
        var chunks: [String] = []
        var isLoading = false
    }

    enum Intent: Hashable, Sendable {
        case tapFireAndForget
        case tapDynamic
        case tapDynamicMainActor
        case tapDynamicStream
        case dynamicFinished(String)
        case chunk(String)
    }

    enum Operation: Hashable, Sendable {
        case logSideEffect
        case fetchDynamic
        case fetchOnMain
        case streamDynamic
    }

    let initialState = State()
    let onSideEffect: @Sendable () -> Void
    let onFetch: @Sendable () async -> String

    init(
        onSideEffect: @escaping @Sendable () -> Void = {},
        onFetch: @escaping @Sendable () async -> String = { "ok" }
    ) {
        self.onSideEffect = onSideEffect
        self.onFetch = onFetch
    }

    func reduce(_ state: inout State, intent: Intent) -> [AsyncWork<Operation, Intent>] {
        switch intent {
        case .tapFireAndForget:
            return [.fireAndForget(.logSideEffect)]
        case .tapDynamic:
            state.isLoading = true
            return [.dynamic(.fetchDynamic, cancelGroup: "fetch", cancelsPrevious: true)]
        case .tapDynamicMainActor:
            state.isLoading = true
            return [.dynamicMainActor(.fetchOnMain)]
        case .tapDynamicStream:
            state.isLoading = true
            return [.dynamicStream(.streamDynamic, cancelGroup: "stream")]
        case .dynamicFinished(let text):
            state.isLoading = false
            state.value = text
            return []
        case .chunk(let piece):
            state.chunks.append(piece)
            return []
        }
    }

    func execute(_ operation: Operation) async -> Intent? {
        switch operation {
        case .logSideEffect:
            onSideEffect()
            return nil
        case .fetchDynamic:
            return await .dynamicFinished(onFetch())
        case .fetchOnMain, .streamDynamic:
            return nil
        }
    }

    @MainActor
    func executeOnMainActor(_ operation: Operation) async -> Intent? {
        guard operation == .fetchOnMain else { return nil }
        return .dynamicFinished("main:\(isOnMainThread())")
    }

    func stream(_ operation: Operation, send: IntentSink<Intent>) async throws {
        guard operation == .streamDynamic else { return }
        await send(.chunk("a"))
        await send(.chunk("b"))
        await send.finish(with: .dynamicFinished("done"))
    }
}

// MARK: - Child Composition Fixture

private struct CounterChildMachine: ExecutableStateMachine {
    struct State: Hashable, Sendable {
        var count = 0
        var isLoading = false
    }

    enum Intent: Hashable, Sendable {
        case load
        case loaded(Int)
        case cancel
    }

    enum Operation: Hashable, Sendable {
        case fetch
    }

    let initialState = State()

    func reduce(_ state: inout State, intent: Intent) -> [AsyncWork<Operation, Intent>] {
        switch intent {
        case .load:
            state.isLoading = true
            return [.dynamic(.fetch, cancelGroup: "load", cancelsPrevious: true)]
        case .loaded(let n):
            state.isLoading = false
            state.count = n
            return []
        case .cancel:
            state.isLoading = false
            return []
        }
    }

    func shouldCancel(_ work: AsyncWork<Operation, Intent>, on intent: Intent, state: State) -> Bool {
        intent == .cancel && work.cancelGroup == "load"
    }

    func execute(_ operation: Operation) async -> Intent? {
        .loaded(42)
    }
}

private struct ParentWithOptionalChild: ExecutableStateMachine {
    struct State: Hashable, Sendable {
        var child: CounterChildMachine.State?
    }

    enum Intent: Hashable, Sendable {
        case present
        case dismiss
        case child(CounterChildMachine.Intent)
    }

    enum Operation: Hashable, Sendable {
        case child(CounterChildMachine.Operation)
    }

    let initialState = State()
    private let childMachine = CounterChildMachine()

    func reduce(_ state: inout State, intent: Intent) -> [AsyncWork<Operation, Intent>] {
        switch intent {
        case .present:
            state.child = CounterChildMachine.State()
            return []
        case .dismiss:
            state.child = nil
            return []
        case .child(let childIntent):
            return childMachine.reduceOptional(
                &state.child,
                intent: childIntent,
                operation: Operation.child,
                intent: Intent.child,
                cancelGroupPrefix: "modal"
            )
        }
    }

    func shouldCancel(_ work: AsyncWork<Operation, Intent>, on intent: Intent, state: State) -> Bool {
        guard case .child(let childOp) = work.operation,
              case .child(let childIntent) = intent,
              let childState = state.child else { return false }
        return childMachine.shouldCancelMapped(
            work,
            childOperation: childOp,
            on: childIntent,
            state: childState,
            cancelGroupPrefix: "modal"
        )
    }

    func execute(_ operation: Operation) async -> Intent? {
        switch operation {
        case .child(let childOp):
            await childMachine.executeMapped(childOp, intent: Intent.child)
        }
    }
}

@Suite("Ergonomics, TaskLocal Propagation & Child Composition")
struct ErgonomicsAndLinkageTests {
    @Test("fireAndForget, dynamic, dynamicMainActor, and dynamicStream deliver cleanly with zero runtime issues")
    @MainActor
    func dynamicAndFireAndForgetWork() async throws {
        let issues = Locked<[String]>([])
        let logged = Locked(0)
        let machine = DynamicWorkMachine(
            onSideEffect: { logged.withLock { $0 += 1 } },
            onFetch: { "payload" }
        )

        let driver = withServices { services in
            services.runtimeIssue = RuntimeIssueReporter { msg in issues.withLock { $0.append(msg) } }
        }
        operation: {
            TestDriver(machine, exhaustivity: .off)
        }

        try await driver.send(.tapFireAndForget)
        try await driver.finish()
        #expect(logged.withLock { $0 } == 1)

        try await driver.send(.tapDynamic)
        try await driver.receive(.dynamicFinished("payload"))
        #expect(driver.state.value == "payload")

        try await driver.send(.tapDynamicMainActor)
        try await driver.receive(.dynamicFinished("main:true"))
        #expect(driver.state.value == "main:true")

        try await driver.send(.tapDynamicStream)
        try await driver.receive(.chunk("a"))
        try await driver.receive(.chunk("b"))
        try await driver.receive(.dynamicFinished("done"))
        try await driver.finish()
        #expect(driver.state.chunks == ["a", "b"])
        #expect(driver.state.value == "done")
        #expect(issues.withLock { $0 }.isEmpty)
    }

    @Test("Verifier rejects unverified dynamic work unless sliceWork or ignoreWork is provided")
    func verifierSoundnessForDynamicWork() {
        let machine = DynamicWorkMachine()

        // 1. fireAndForget is sound without any sliceWork
        let fireResult = machine.verify {
            allow(.tapFireAndForget).upTo(1)
            always("value stays empty") { $0.value.isEmpty }
        }
        #expect(fireResult.passed)

        // 2. .dynamic without sliceWork / ignoreWork must FAIL loudly
        let unverifiedDynamic = machine.verify {
            allow(.tapDynamic).unless(\.isLoading).upTo(1)
        }
        #expect(!unverifiedDynamic.passed)
        #expect(unverifiedDynamic.counterexample?.propertyName.contains("Unverified dynamic work") == true)

        // 3. .dynamicStream without sliceWork / ignoreWork must FAIL loudly
        let unverifiedStream = machine.verify {
            allow(.tapDynamicStream).unless(\.isLoading).upTo(1)
        }
        #expect(!unverifiedStream.passed)
        #expect(unverifiedStream.counterexample?.propertyName.contains("Unverified dynamic work") == true)

        // 4. .dynamic WITH sliceWork passes cleanly
        let slicedDynamic = machine.verify {
            allow(.tapDynamic).unless(\.isLoading).upTo(1)
            sliceWork { (op: DynamicWorkMachine.Operation) -> [DynamicWorkMachine.Intent]? in
                op == .fetchDynamic ? [.dynamicFinished("ok")] : nil
            }
            eventuallyFinishes("loading settles", \.isLoading)
            mustReach("value populated") { $0.value == "ok" }
        }
        #expect(slicedDynamic.passed)
    }

    @Test("ProofIgnored.some wraps non-optional values cleanly for optional ProofIgnored payloads")
    func proofIgnoredOptionalHelper() {
        let optionalMessage: ProofIgnored<String?> = .some("Offline")
        let nilMessage: ProofIgnored<String?> = nil
        #expect(optionalMessage.wrappedValue == "Offline")
        #expect(nilMessage.wrappedValue == nil)
        #expect(optionalMessage == nilMessage)
    }

    @Test("Background work runs off MainActor while preserving caller TaskLocals and init-time WorkContextBridge")
    @MainActor
    func backgroundWorkPreservesTaskLocalsAndBridge() async throws {
        let observed = Locked<(tag: String, onMain: Bool)?>(nil)
        let machine = DynamicWorkMachine(onFetch: {
            let entry = (tag: ProbeTaskLocal.tag, onMain: isOnMainThread())
            observed.withLock { $0 = entry }
            return entry.tag
        })

        // 1. Send-time @TaskLocal inheritance (no bridge needed)
        let vm = ViewModel(machine)
        let handle = ProbeTaskLocal.$tag.withValue("send-scope") {
            vm.send(.tapDynamic)
        }
        await handle.wait()
        let first = try #require(observed.withLock { $0 })
        #expect(first.tag == "send-scope")
        #expect(!first.onMain)

        // 2. Init-time WorkContextBridge (e.g. swift-dependencies captured at ViewModel.init,
        //    used later outside the scope from a UIKit tap)
        let bridge = WorkContextBridge {
            let captured = ProbeTaskLocal.tag
            return { body in
                await ProbeTaskLocal.$tag.withValue(captured) {
                    await body()
                }
            }
        }
        let bridgedVM = withServices { services in
            services.workContext = bridge
        } operation: {
            ProbeTaskLocal.$tag.withValue("init-scope") {
                ViewModel(machine)
            }
        }
        // Dispatched OUTSIDE ProbeTaskLocal.$tag.withValue:
        let handle2 = bridgedVM.send(.tapDynamic)
        await handle2.wait()
        let second = try #require(observed.withLock { $0 })
        #expect(second.tag == "init-scope")
        #expect(!second.onMain)
        #expect(bridgedVM.state.value == "init-scope")
    }

    @Test("AsyncWork.map, ExecutableStateMachine child helpers, and ScopedViewModel.scopeIfPresent")
    @MainActor
    func childCompositionAndDismissalSafeScoping() async throws {
        // Test AsyncWork.map cancelGroupPrefix & kind preservation
        let childWork = AsyncWork<CounterChildMachine.Operation, CounterChildMachine.Intent>.dynamic(
            .fetch, cancelGroup: "load", cancelsPrevious: true, debounce: .milliseconds(50)
        )
        let mapped = childWork.map(
            operation: ParentWithOptionalChild.Operation.child,
            intent: ParentWithOptionalChild.Intent.child,
            cancelGroupPrefix: "modal"
        )
        #expect(mapped.cancelGroup == "modal.load")
        #expect(mapped.cancelsPreviousInGroup)
        #expect(mapped.debounceDuration == .milliseconds(50))

        // Test ExecutableStateMachine child composition + shouldCancelMapped
        let parent = ParentWithOptionalChild()
        var state = parent.initialState
        _ = parent.reduce(&state, intent: .present)
        let spawned = parent.reduce(&state, intent: .child(.load))
        #expect(spawned.count == 1)
        #expect(spawned[0].cancelGroup == "modal.load")
        #expect(parent.shouldCancel(spawned[0], on: .child(.cancel), state: state))

        // Test ScopedViewModel.scopeIfPresent dismissal safety
        let rootVM = ViewModel(parent)
        let scopedRoot = rootVM.scope(state: \.self, intent: { $0 })
        #expect(scopedRoot.scopeIfPresent(state: \.child, intent: ParentWithOptionalChild.Intent.child) == nil)

        rootVM.send(.present)
        let modalVM = try #require(
            scopedRoot.scopeIfPresent(state: \.child, intent: ParentWithOptionalChild.Intent.child)
        )
        var observedCounts: [Int] = []
        let token = modalVM.observe(\.count) { observedCounts.append($0) }
        defer { token.cancel() }

        let loadHandle = modalVM.send(.load)
        await loadHandle.wait()
        #expect(modalVM.state.count == 42)
        #expect(observedCounts == [0, 42])

        // Parent dismisses modal (sets child to nil) — dismissing view keeps last non-nil state safely!
        rootVM.send(.dismiss)
        #expect(rootVM.state.child == nil)
        #expect(modalVM.state.count == 42)
        #expect(observedCounts == [0, 42])
    }
}
