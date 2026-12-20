import Foundation
import os
import Testing
import Verity
import VerityTesting

/// A realistic chat-style reply machine exercising payload-carrying `ProofIgnored` intents,
/// finite SSE streams (`onSuccess`/`onFailure`), unbounded polling streams, and external cancellation.
private struct ReplyStreamMachine: StateMachine {
    enum Delta: CaseIterable, Hashable, Sendable {
        case chunk
        case rewind
    }

    enum FetchOutcome: CaseIterable, Hashable, Sendable {
        case ok
        case offline
        case serverError
    }

    struct State: Hashable, Sendable {
        var isActive = false
        var isLoading = false
        var isStreaming = false
        var hasPartialText = false
        var completedTurns = 0
        var generation = 0
        @ProofIgnored var messages: [String] = []
        @ProofIgnored var liveText = ""
    }

    enum Intent: Hashable, Sendable {
        case appear
        case stop
        case send
        case pollTick
        case fetched(generation: Int, outcome: FetchOutcome, items: ProofIgnored<[String]> = [])
        case delta(Delta, text: ProofIgnored<String> = "")
        case streamFinished(ok: Bool, finalMessage: ProofIgnored<String?> = nil)
    }

    enum Operation: Hashable, Sendable {
        case poll
        case fetch(generation: Int)
        case followReply
    }

    typealias Work = AsyncWork<Operation, Intent>

    let initialState = State()

    func reduce(_ state: inout State, intent: Intent) -> [Work] {
        switch intent {
        case .appear:
            guard !state.isActive else { return [] }
            state.isActive = true
            state.isLoading = true
            state.generation += 1
            let gen = state.generation
            return [
                .stream(.poll, emits: [.pollTick], cancelGroup: "poll"),
                .branching(
                    .fetch(generation: gen),
                    outcomes: FetchOutcome.self,
                    map: { .fetched(generation: gen, outcome: $0) },
                    cancelGroup: "fetch",
                    cancelsPrevious: true
                ),
            ]
        case .stop:
            state.isActive = false
            state.isLoading = false
            state.generation += 1
            return []
        case .pollTick:
            guard state.isActive, !state.isLoading else { return [] }
            state.isLoading = true
            state.generation += 1
            let gen = state.generation
            return [
                .branching(
                    .fetch(generation: gen),
                    outcomes: FetchOutcome.self,
                    map: { .fetched(generation: gen, outcome: $0) },
                    cancelGroup: "fetch",
                    cancelsPrevious: true
                ),
            ]
        case .fetched(let gen, let outcome, let items):
            guard state.isActive, gen == state.generation else { return [] }
            state.isLoading = false
            if outcome == .ok, !items.wrappedValue.isEmpty {
                state.messages.append(contentsOf: items.wrappedValue)
            }
            return []
        case .send:
            guard state.isActive, !state.isStreaming else { return [] }
            state.isStreaming = true
            state.hasPartialText = false
            state.liveText = ""
            return [
                .stream(
                    .followReply,
                    emits: Delta.self,
                    map: { .delta($0) },
                    onSuccess: .streamFinished(ok: true),
                    onFailure: .streamFinished(ok: false),
                    cancelGroup: "reply",
                    cancelsPrevious: true
                ),
            ]
        case .delta(let delta, let text):
            guard state.isStreaming else { return [] }
            switch delta {
            case .chunk:
                state.hasPartialText = true
                state.liveText += text.wrappedValue
            case .rewind:
                state.hasPartialText = false
                state.liveText = ""
            }
            return []
        case .streamFinished(let ok, let finalMessage):
            guard state.isStreaming else { return [] }
            state.isStreaming = false
            state.hasPartialText = false
            if ok {
                state.completedTurns += 1
                if let msg = finalMessage.wrappedValue {
                    state.messages.append(msg)
                }
            }
            return []
        }
    }

    func shouldCancel(_ work: Work, on intent: Intent, state: State) -> Bool {
        switch (work.operation, intent) {
        case (.poll, .stop), (.fetch, .stop):
            true
        default:
            false
        }
    }

    func cancellationIntent(for intent: Intent) -> Intent? {
        intent == .appear ? .stop : nil
    }
}

@Suite("Production Ergonomics, Finite Streams, Proof Slicing & Diagnostics")
struct ProductionErgonomicsTests {
    @Test("ProofIgnored literal and unlabeled initializers preserve values and ignore identity")
    func proofIgnoredLiterals() {
        let nilVal: ProofIgnored<String?> = nil
        let strVal: ProofIgnored<String> = "hello"
        let arrVal: ProofIgnored<[Int]> = [1, 2, 3]
        let boolVal: ProofIgnored<Bool> = true
        let intVal: ProofIgnored<Int> = 42
        let unlabeled = ProofIgnored(["a", "b"])

        #expect(nilVal.wrappedValue == nil)
        #expect(strVal.wrappedValue == "hello")
        #expect(arrVal.wrappedValue == [1, 2, 3])
        #expect(boolVal.wrappedValue == true)
        #expect(intVal.wrappedValue == 42)
        #expect(unlabeled.wrappedValue == ["a", "b"])

        // Proof equality ignores wrapped payloads
        #expect(ProofIgnored("a") == ProofIgnored("b"))
        #expect(ProofIgnored([1]) == ProofIgnored([2, 3]))
    }

    @Test("Finite stream terminates fairly in proofs even when maxStreamEmissions is 0")
    func finiteStreamLivenessAndTermination() {
        let result = ReplyStreamMachine().verify {
            allow(.appear).unless(\.isActive).upTo(1)
            allow(.send).when(\.isActive && !\.isStreaming).upTo(1)

            ignoreWork(.poll)
            ignoreExternalCancellations()
            maxStreamEmissions(0)

            eventuallyFinishes("reply stream finishes", \.isStreaming)
            eventuallyFinishes("initial fetch finishes", \.isLoading)
            mustReach("turn completed", \.completedTurns == 1)
            requireFullCoverage()
        }

        #expect(result.passed, "\(result.report)\n\(result.coverageReport)")
        #expect(result.boundsHit.contains(.externalCancellationsExcluded))
        #expect(result.report.contains("external cancellations (cancellationIntent) were excluded"))
    }

    @Test("Finite stream explores intermediate emissions and terminal outcomes across cancel races")
    func finiteStreamEmissionsAndCancelRaces() {
        let result = ReplyStreamMachine().verify {
            allow(.appear).unless(\.isActive).upTo(1)
            allow(.send).when(\.isActive && !\.isStreaming).upTo(1)

            ignoreWork(.poll)
            sliceWork { op in
                if case .fetch(let gen) = op {
                    return [.fetched(generation: gen, outcome: .ok)]
                }
                return nil
            }
            maxStreamEmissions(1)
            simulateCancelRaces()

            eventuallyFinishes("reply stream settles", \.isStreaming)
            mustReach("saw partial text", \.hasPartialText)
            mustReach("completed turn", \.completedTurns == 1)
            requireFullCoverage()
        }

        #expect(result.passed, "\(result.report)\n\(result.coverageReport)")
    }

    @Test("Finite stream lifts terminalOutcomes cleanly through Scope and Compose")
    func finiteStreamCompositionLifting() {
        struct ParentState: Hashable, Sendable {
            var child = ReplyStreamMachine.State()
        }
        enum ParentIntent: Hashable, Sendable {
            case child(ReplyStreamMachine.Intent)
        }
        enum ParentWork: Hashable, Sendable {
            case child(ReplyStreamMachine.Work)
        }

        let composed = Compose<ParentState, ParentIntent, ParentWork>(initialState: ParentState()) {
            Scope(
                state: \.child,
                intent: CaseLens(
                    embed: ParentIntent.child,
                    extract: { if case .child(let inner) = $0 { inner } else { nil } }
                ),
                work: CaseLens(
                    embed: ParentWork.child,
                    extract: { if case .child(let inner) = $0 { inner } else { nil } }
                ),
                ReplyStreamMachine()
            )
        }

        let result = composed.verify {
            allow(.child(.appear)).unless(\.child.isActive).upTo(1)
            allow(.child(.send)).when(\.child.isActive && !\.child.isStreaming).upTo(1)

            ignoreWork { work in
                if case .child(let inner) = work, inner.operation == .poll {
                    return true
                }
                return false
            }
            ignoreExternalCancellations()
            maxStreamEmissions(1)

            eventuallyFinishes("composed finite stream finishes", \.child.isStreaming)
            mustReach("child completed", \.child.completedTurns == 1)
        }

        #expect(result.passed, "\(result.report)")
    }

    @Test("ViewModel execute: delivers ProofIgnored payloads, validates outcomes, and auto-finishes finite streams")
    @MainActor
    func viewModelExecuteAndFiniteStreamAutoFinish() async {
        struct StreamError: Error {}
        let issues = IssueRecorder()

        let vm = withServices { services in
            services.runtimeIssue = RuntimeIssueReporter { issues.record($0) }
        } operation: {
            ViewModel(
                ReplyStreamMachine(),
                onStream: { op, send in
                    switch op {
                    case .poll:
                        try await Task.sleep(for: .seconds(60))
                    case .followReply:
                        await send(.delta(.chunk, text: "Hello "))
                        await send(.delta(.chunk, text: "Verity"))
                    // Return normally without calling send.finish — ViewModel auto-delivers `onSuccess`.
                    default:
                        break
                    }
                },
                execute: { op in
                    switch op {
                    case .fetch(let gen):
                        .fetched(generation: gen, outcome: .ok, items: ["m1", "m2"])
                    default:
                        nil
                    }
                }
            )
        }

        let appearHandle = vm.send(.appear)
        for _ in 0..<40 where vm.isLoading {
            try? await Task.sleep(for: .milliseconds(5))
        }
        #expect(vm.messages == ["m1", "m2"])

        let sendHandle = vm.send(.send)
        await sendHandle.wait()

        #expect(!vm.isStreaming)
        #expect(vm.completedTurns == 1)
        #expect(vm.liveText == "Hello Verity")
        #expect(issues.recorded.isEmpty, "ProofIgnored payloads must match declared outcomes with zero runtime issues")

        appearHandle.cancel()
        #expect(!vm.isActive)

        // Now verify throwing finite stream auto-delivers `onFailure` and explicit `send.finish` does not
        // double-deliver
        let failVM = ViewModel(
            ReplyStreamMachine(),
            onStream: { op, send in
                if case .followReply = op {
                    await send(.delta(.chunk, text: "partial"))
                    throw StreamError()
                }
            },
            execute: { op in
                if case .fetch(let gen) = op {
                    return .fetched(generation: gen, outcome: .ok)
                }
                return nil
            }
        )
        let h1 = failVM.send(.appear)
        let h2 = failVM.send(.send)
        await h2.wait()
        #expect(!failVM.isStreaming)
        #expect(failVM.completedTurns == 0)
        h1.cancel()

        // Explicit `send.finish(with:)` carries a runtime payload and suppresses automatic onSuccess.
        let explicitFinishVM = ViewModel(
            ReplyStreamMachine(),
            onStream: { op, send in
                if case .followReply = op {
                    await send(.delta(.chunk, text: "Hi"))
                    await send.finish(with: .streamFinished(ok: true, finalMessage: .init("Final stored reply")))
                }
            },
            execute: { op in
                if case .fetch(let gen) = op {
                    return .fetched(generation: gen, outcome: .ok)
                }
                return nil
            }
        )
        let h3 = explicitFinishVM.send(.appear)
        let h4 = explicitFinishVM.send(.send)
        await h4.wait()
        #expect(explicitFinishVM.completedTurns == 1)
        #expect(explicitFinishVM.messages == ["Final stored reply"])
        h3.cancel()
    }

    @Test("ViewModel execute: reports runtime issue if an unproved intent is returned")
    @MainActor
    func viewModelExecuteReportsUnprovedOutcome() async {
        let issues = IssueRecorder()
        let vm = withServices { services in
            services.runtimeIssue = RuntimeIssueReporter { issues.record($0) }
        } operation: {
            ViewModel(
                ReplyStreamMachine(),
                onStream: { _, _ in },
                execute: { _ in
                    // `.stop` is NOT a declared outcome of `.fetch`!
                    .stop
                }
            )
        }
        let handle = vm.send(.appear)
        await handle.wait()
        #expect(issues.recorded.count == 1)
        #expect(issues.recorded[0].contains("not one of its declared outcomes"))
    }

    @Test("TestDriver execute: handles ProofIgnored payloads and finite stream auto-completion")
    @MainActor
    func driverExecuteAndFiniteStream() async throws {
        let driver = TestDriver(
            ReplyStreamMachine(),
            onStream: { op, send in
                if case .followReply = op {
                    await send(.delta(.chunk, text: "streamed"))
                }
            },
            execute: { op in
                if case .fetch(let gen) = op {
                    return .fetched(generation: gen, outcome: .ok, items: ["cached"])
                }
                return nil
            }
        )

        try await driver.send(.appear) { state in
            state.isActive = true
            state.isLoading = true
            state.generation = 1
        }
        try await driver.receive(.fetched(generation: 1, outcome: .ok)) { state in
            state.isLoading = false
            state.messages = ["cached"]
        }
        #expect(driver.state.messages == ["cached"])

        try await driver.send(.send) { state in
            state.isStreaming = true
        }
        try await driver.receive(.delta(.chunk)) { state in
            state.hasPartialText = true
            state.liveText = "streamed"
        }
        try await driver.receive(.streamFinished(ok: true)) { state in
            state.isStreaming = false
            state.hasPartialText = false
            state.completedTurns = 1
        }
        #expect(driver.state.liveText == "streamed")
    }

    @Test("StateSpaceDiagnostics reports in-flight work bags and clean labels omit verbose machine prefixes")
    func diagnosticsAndCleanLabels() {
        let result = ReplyStreamMachine().verify {
            allow(.appear).unless(\.isActive).upTo(1)
            allow(.send).when(\.isActive && !\.isStreaming).upTo(1)

            // Deliberately tiny maxStates cap to exercise StateSpaceDiagnostics report
            maxStates(10)
            allowBoundedExploration()
        }

        #expect(result.passed)
        #expect(result.stateSpaceDiagnostics.distinctInFlightBags > 1)
        #expect(!result.stateSpaceDiagnostics.inFlightWorkCardinalities.isEmpty)
        #expect(result.report.contains("In-Flight Work Bags:"))

        // Coverage labels should NOT contain verbose enclosing `ReplyStreamMachine.` prefixes
        #expect(!result.coverageReport.contains("ReplyStreamMachine.FetchOutcome"))
        #expect(!result.coverageReport.contains("ReplyStreamMachine.Delta"))
    }
}

private final class IssueRecorder: Sendable {
    private let items = OSAllocatedUnfairLock<[String]>(initialState: [])
    var recorded: [String] {
        items.withLock { $0 }
    }

    func record(_ message: String) {
        items.withLock { $0.append(message) }
    }
}
