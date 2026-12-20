import Foundation
import Observation
import os
import Testing
import Verity
import VerityTesting
#if canImport(SwiftUI)
    import SwiftUI
#endif

// MARK: - Helpers

/// Polls `condition` on `@MainActor` until it holds or ~2 seconds pass.
@MainActor
private func eventually(_ condition: @MainActor () -> Bool) async -> Bool {
    for _ in 0..<2000 {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(1))
    }
    return condition()
}

private struct FeedMachine: StateMachine {
    struct Child: Hashable, Sendable {
        var title = "feed"
        @ProofIgnored var rows: [String] = []
    }

    struct State: Hashable, Sendable {
        var phase = 0
        @ProofIgnored var items: [String] = []
        var child = Child()
    }

    enum Intent: Hashable, Sendable {
        case loaded([String])
        case childLoaded([String])
        case bump
        case noop
    }

    typealias Work = Never
    let initialState = State()

    func reduce(_ state: inout State, intent: Intent) -> [Work] {
        switch intent {
        case .loaded(let items): state.items = items
        case .childLoaded(let rows): state.child.rows = rows
        case .bump: state.phase += 1
        case .noop: break
        }
        return []
    }
}

private struct ThemeMachine: StateMachine {
    struct State: Hashable, Sendable {
        @SharedValue var theme: String
        var taps = 0

        init(box: SharedBox<String>) {
            _theme = SharedValue(box: box)
        }
    }

    enum Intent: Hashable, Sendable {
        case setTheme(String)
        case tap
    }

    typealias Work = Never
    let initialState: State

    func reduce(_ state: inout State, intent: Intent) -> [Work] {
        switch intent {
        case .setTheme(let theme): state.theme = theme
        case .tap: state.taps += 1
        }
        return []
    }
}

private struct NestedMachine: StateMachine {
    struct Leaf: Hashable, Sendable {
        var count = 0
    }

    struct Inner: Hashable, Sendable {
        var leaf = Leaf()
    }

    struct State: Hashable, Sendable {
        var inner = Inner()
    }

    enum Intent: Hashable, Sendable {
        case increment
    }

    typealias Work = Never
    let initialState = State()

    func reduce(_ state: inout State, intent _: Intent) -> [Work] {
        state.inner.leaf.count += 1
        return []
    }
}

private enum GreetingKey: ServiceKey {
    static let liveValue = "live"
}

private extension ServiceValues {
    var greeting: String {
        get { self[GreetingKey.self] }
        set { self[GreetingKey.self] = newValue }
    }
}

private struct GreetMachine: StateMachine {
    struct State: Hashable, Sendable {
        var heard: [String] = []
    }

    enum Intent: Hashable, Sendable {
        case ask
        case heard(String)
    }

    enum Work: Hashable, Sendable {
        case fetchGreeting
    }

    let initialState = State()

    func reduce(_ state: inout State, intent: Intent) -> [Work] {
        switch intent {
        case .ask:
            return [.fetchGreeting]
        case .heard(let greeting):
            state.heard.append(greeting)
            return []
        }
    }

    func outcomes(of _: Work) -> [Intent] {
        [.heard("any")]
    }
}

private struct CheckoutMachine: StateMachine {
    enum PaymentOutcome: CaseIterable, Hashable, Sendable {
        case approved, declined, requires3DS
    }

    struct State: Hashable, Sendable {
        var status = "idle"
    }

    enum Intent: Hashable, Sendable {
        case pay
        case result(PaymentOutcome)
    }

    typealias Work = AsyncWork<String, Intent>
    let initialState = State()

    func reduce(_ state: inout State, intent: Intent) -> [Work] {
        switch intent {
        case .pay:
            state.status = "paying"
            return [.branching("charge", outcomes: PaymentOutcome.self, map: Intent.result)]
        case .result(let outcome):
            state.status = "\(outcome)"
            return []
        }
    }
}

private struct SearchMachine: StateMachine {
    struct State: Hashable, Sendable {
        var query = ""
        var results: [String] = []
    }

    enum Intent: Hashable, Sendable {
        case queryChanged(String)
        case searched(String)
    }

    typealias Work = AsyncWork<String, Intent>
    let initialState = State()

    func reduce(_ state: inout State, intent: Intent) -> [Work] {
        switch intent {
        case .queryChanged(let query):
            state.query = query
            return [
                .debounced(query, for: .milliseconds(300), onComplete: .searched(query), cancelGroup: "search"),
            ]
        case .searched(let query):
            state.results.append(query)
            return []
        }
    }
}

private struct AppState: Hashable, Sendable {
    var search = SearchMachine.State()
}

private enum AppIntent: Hashable, Sendable {
    case search(SearchMachine.Intent)
}

private enum AppWork: Hashable, Sendable {
    case search(SearchMachine.Work)
}

private let searchIntentLens = CaseLens<AppIntent, SearchMachine.Intent>(
    embed: AppIntent.search,
    extract: { if case .search(let intent) = $0 { intent } else { nil } }
)

private let searchWorkLens = CaseLens<AppWork, SearchMachine.Work>(
    embed: AppWork.search,
    extract: { if case .search(let work) = $0 { work } else { nil } }
)

private func makeComposedSearchApp() -> Compose<AppState, AppIntent, AppWork> {
    Compose(initialState: AppState()) {
        Scope(state: \.search, intent: searchIntentLens, work: searchWorkLens, SearchMachine())
    }
}

private struct LoadMachine: StateMachine {
    enum Phase: Hashable, Sendable {
        case idle, loading, loaded, cancelled
    }

    struct State: Hashable, Sendable {
        var phase = Phase.idle
    }

    enum Intent: Hashable, Sendable {
        case load, loaded, loadCancelled
    }

    typealias Work = AsyncWork<String, Intent>
    let initialState = State()

    func reduce(_ state: inout State, intent: Intent) -> [Work] {
        switch intent {
        case .load:
            state.phase = .loading
            return [.run("fetch", onComplete: .loaded)]
        case .loaded:
            state.phase = .loaded
            return []
        case .loadCancelled:
            state.phase = .cancelled
            return []
        }
    }

    func cancellationIntent(for intent: Intent) -> Intent? {
        intent == .load ? .loadCancelled : nil
    }
}

private final class RecordingBackend: PersistenceBackend, Sendable {
    private let saved = OSAllocatedUnfairLock<Int?>(initialState: nil)

    func load() -> Int? {
        nil
    }

    func save(_ value: Int) {
        saved.withLock { $0 = value }
    }

    var lastSaved: Int? {
        saved.withLock { $0 }
    }
}

private struct Row: Identifiable, Hashable, Sendable {
    let id: Int
    var title = ""
}

// MARK: - Tests

@Suite("Runtime regressions (observation, scoping, work lifecycle, collections)")
struct RuntimeRegressionTests {
    // MARK: Presentation-level change detection

    @Test("A change confined to a @ProofIgnored field reaches observe, observe(keyPath), states, slices, and scopes")
    @MainActor
    func proofIgnoredOnlyChangesNotifyEveryObserver() async {
        let vm = ViewModel(FeedMachine())
        var wholeStateCalls = 0
        var itemSnapshots: [[String]] = []
        var scopedRows: [[String]] = []

        let whole = vm.observe(deliverInitial: false) { _ in wholeStateCalls += 1 }
        let items = vm.observe(\.items, deliverInitial: false) { itemSnapshots.append($0) }
        let slice = vm.slice(\.items)
        let scoped = vm.scope(state: \.child, intent: { (intent: FeedMachine.Intent) in intent })
        let scopedToken = scoped.observe(\.rows, deliverInitial: false) { scopedRows.append($0) }
        var stream = vm.states.makeAsyncIterator()
        _ = await stream.next()

        let invalidated = OSAllocatedUnfairLock(initialState: false)
        withObservationTracking {
            _ = vm.items
        } onChange: {
            invalidated.withLock { $0 = true }
        }

        vm.send(.loaded(["a", "b"]))

        #expect(vm.items == ["a", "b"])
        #expect(wholeStateCalls == 1)
        #expect(itemSnapshots == [["a", "b"]])
        #expect(slice.value == ["a", "b"])
        #expect(invalidated.withLock { $0 })
        #expect(await stream.next()?.items == ["a", "b"])

        vm.send(.childLoaded(["row"]))
        #expect(scopedRows == [["row"]])
        #expect(wholeStateCalls == 2)

        whole.cancel()
        items.cancel()
        scopedToken.cancel()
    }

    @Test("Dispatches that change nothing observable still do not notify")
    @MainActor
    func unchangedStateStaysDeduplicated() {
        let vm = ViewModel(FeedMachine())
        var calls = 0
        let token = vm.observe(deliverInitial: false) { _ in calls += 1 }

        vm.send(.loaded(["a"]))
        #expect(calls == 1)
        vm.send(.noop)
        vm.send(.loaded(["a"])) // same payload: equal by value, so nothing to render
        #expect(calls == 1)
        vm.send(.bump)
        #expect(calls == 2)
        token.cancel()
    }

    @Test("@SharedValue(box:) notifies on reducer writes and on writes made to the box elsewhere")
    @MainActor
    func sharedValueChangesNotifyObservers() async {
        let box = SharedBox(wrappedValue: "light")
        let vm = ViewModel(ThemeMachine(initialState: .init(box: box)))
        let unrelated = ViewModel(FeedMachine())
        var themes: [String] = []
        var unrelatedCalls = 0
        let token = vm.observe(\.theme, deliverInitial: false) { themes.append($0) }
        let unrelatedToken = unrelated.observe(deliverInitial: false) { _ in unrelatedCalls += 1 }

        vm.send(.setTheme("dark"))
        #expect(themes == ["dark"])

        let invalidated = OSAllocatedUnfairLock(initialState: false)
        withObservationTracking {
            _ = vm.theme
        } onChange: {
            invalidated.withLock { $0 = true }
        }

        box.value = "sepia" // another feature, or a background work handler
        #expect(await eventually { themes == ["dark", "sepia"] })
        #expect(invalidated.withLock { $0 })
        #expect(vm.theme == "sepia")
        #expect(unrelatedCalls == 0)

        token.cancel()
        unrelatedToken.cancel()
    }

    // MARK: IdentifiedList

    @Test("IdentifiedList reorders without trapping or losing elements")
    func identifiedListReordering() {
        var list: IdentifiedList<Row> = [Row(id: 3), Row(id: 1), Row(id: 2)]

        list.sort { $0.id < $1.id }
        #expect(list.ids == [1, 2, 3])

        list.reverse()
        #expect(list.ids == [3, 2, 1])

        list.swapAt(0, 1)
        #expect(list.ids == [2, 3, 1])
        #expect(list.count == 3)

        list.move(fromOffsets: IndexSet(integer: 0), toOffset: 3)
        #expect(list.ids == [3, 1, 2])
        list.move(fromOffsets: IndexSet([1, 2]), toOffset: 0)
        #expect(list.ids == [1, 2, 3])

        let pivot = list.partition { $0.id.isMultiple(of: 2) }
        #expect(pivot == 2)
        #expect(Set(list.ids[..<pivot]) == [1, 3])
        #expect(list.ids[pivot...].elementsEqual([2]))

        var generator = SystemRandomNumberGenerator()
        list.shuffle(using: &generator)
        list.shuffle()
        #expect(Set(list.ids) == [1, 2, 3])
        #expect(list.count == 3)
        #expect(list.allSatisfy { list[id: $0.id] == $0 })
    }

    @Test("IdentifiedList positional assignment keeps IDs unique and storage consistent")
    func identifiedListPositionalAssignment() {
        var list: IdentifiedList<Row> = [Row(id: 1), Row(id: 2), Row(id: 3)]

        list[0].title = "one"
        #expect(list[id: 1]?.title == "one")

        list[0] = Row(id: 9, title: "nine") // replaces the slot with a brand-new ID
        #expect(list.ids == [9, 2, 3])
        #expect(list[id: 1] == nil)

        list[0] = Row(id: 3, title: "moved") // ID already lives at position 2: it moves here
        #expect(list.ids == [3, 2])
        #expect(list[id: 3]?.title == "moved")
        #expect(list[id: 9] == nil)
        #expect(list.map(\.id) == [3, 2])
    }

    // MARK: Scoping

    @Test("Chained scope(...).scope(...) works without retaining the intermediate projection")
    @MainActor
    func chainedScopesStayUsable() {
        let vm = ViewModel(NestedMachine())
        let leaf = vm
            .scope(state: \.inner, intent: { (intent: NestedMachine.Intent) in intent })
            .scope(state: \.leaf, intent: { (intent: NestedMachine.Intent) in intent })

        var counts: [Int] = []
        let token = leaf.observe(\.count) { counts.append($0) }

        #expect(leaf.state.count == 0)
        leaf.send(.increment)
        #expect(leaf.count == 1)
        #expect(vm.inner.leaf.count == 1)
        #expect(counts == [0, 1])
        token.cancel()
    }

    @Test("A projection outliving its root returns its last state, ignores sends, and finishes its stream")
    @MainActor
    func scopedViewModelOutlivesRoot() async {
        var vm: ViewModel<NestedMachine>? = ViewModel(NestedMachine())
        let inner = vm?.scope(state: \.inner, intent: { (intent: NestedMachine.Intent) in intent })
        let leaf = inner?.scope(state: \.leaf, intent: { (intent: NestedMachine.Intent) in intent })
        vm?.send(.increment)
        #expect(leaf?.count == 1)

        let liveStream = leaf?.states
        let reader = Task { @MainActor in
            var seen: [Int] = []
            if let liveStream {
                for await value in liveStream {
                    seen.append(value.count)
                }
            }
            return seen
        }
        await Task.yield()

        vm = nil

        #expect(await reader.value == [1]) // finished instead of suspending forever
        #expect(inner?.state.leaf.count == 1)
        #expect(leaf?.state.count == 1)
        leaf?.send(.increment)
        #expect(leaf?.state.count == 1)

        var lateValues: [Int] = []
        if let lateStream = leaf?.states {
            for await value in lateStream {
                lateValues.append(value.count)
            }
        }
        #expect(lateValues == [1])
    }

    // MARK: Services

    @Test("withServices overrides reach background work handlers")
    @MainActor
    func serviceOverridesReachWorkHandlers() async {
        let handler: @Sendable (GreetMachine.Work) async -> GreetMachine.Intent? = { _ in
            @Service(\.greeting) var greeting
            return .heard(greeting)
        }

        // Override active when the ViewModel is created.
        let created = withServices { $0.greeting = "at-creation" } operation: {
            ViewModel(GreetMachine(), perform: handler)
        }
        await created.send(.ask).wait()
        #expect(created.heard == ["at-creation"])

        // Override active only around `send`.
        let plain = ViewModel(GreetMachine(), perform: handler)
        let handle = withServices { $0.greeting = "at-send" } operation: {
            plain.send(.ask)
        }
        await handle.wait()
        await plain.send(.ask).wait()
        #expect(plain.heard == ["at-send", "live"])
    }

    // MARK: Branching

    @Test("Branching work delivers the outcome the handler chooses, not the first declared one")
    @MainActor
    func branchingDeliversChosenOutcome() async {
        let vm = ViewModel(
            CheckoutMachine(),
            onBranch: { _ in .result(.declined) },
            run: { _ in Issue.record("run must not be used for branching work when onBranch is set") }
        )
        await vm.send(.pay).wait()
        #expect(vm.status == "declined")
    }

    @Test("Branching work with several outcomes and no onBranch reports an issue instead of guessing")
    @MainActor
    func branchingWithoutChooserReportsIssue() async {
        let issues = OSAllocatedUnfairLock(initialState: [String]())
        let vm = withServices { services in
            services.runtimeIssue = RuntimeIssueReporter { message in issues.withLock { $0.append(message) } }
        } operation: {
            ViewModel(CheckoutMachine(), run: { _ in })
        }
        await vm.send(.pay).wait()
        #expect(vm.status == "paying")
        #expect(issues.withLock { $0 }.contains { $0.contains("onBranch") })
    }

    // MARK: Composition metadata

    @Test("Debounce and cancel-previous survive composing a child's AsyncWork into a parent Work enum")
    @MainActor
    func debounceSurvivesComposition() async {
        let app = makeComposedSearchApp()
        let ran = OSAllocatedUnfairLock(initialState: [String]())
        let clock = TestClock()
        let vm = ViewModel(app, clock: clock) { work in
            guard case .search(let childWork) = work, case .run(let onComplete) = childWork.kind else {
                return nil
            }
            ran.withLock { $0.append(childWork.operation) }
            return .search(onComplete)
        }

        var scratch = SearchMachine.State()
        let sampleWork = SearchMachine().reduce(&scratch, intent: .queryChanged("x"))[0]
        let metadata = app.workMetadata(for: .search(sampleWork))
        #expect(metadata.debounce == .milliseconds(300))
        #expect(metadata.cancelsPreviousInGroup)
        #expect(metadata.cancelGroup?.hasSuffix("/search") == true)

        vm.send(.search(.queryChanged("sw")))
        vm.send(.search(.queryChanged("swift")))
        // The second keystroke superseded the first instead of running alongside it.
        #expect(vm.inFlightWork.count == 1)

        #expect(await eventually { clock.pendingSleepCount == 1 })
        #expect(ran.withLock { $0 }.isEmpty) // still debouncing: nothing ran yet

        await clock.advance(by: .milliseconds(300))
        await vm.waitForWork()
        #expect(ran.withLock { $0 } == ["swift"])
        #expect(vm.search.results == ["swift"])
    }

    // MARK: Work lifecycle

    @Test("Once an outcome is delivered, cancelling its origin intent can no longer undo it")
    @MainActor
    func deliveredOutcomeCannotBeCancelled() async {
        let vm = ViewModel(LoadMachine(), run: { _ in })
        var phases: [LoadMachine.Phase] = []
        let token = vm.observe { state in
            phases.append(state.phase)
            if state.phase == .loaded {
                vm.cancel(.load) // arrives right after the result was applied
            }
        }

        vm.send(.load)
        #expect(await eventually { vm.phase != .loading })
        await vm.waitForWork()

        #expect(phases == [.idle, .loading, .loaded])
        #expect(vm.inFlightWork.isEmpty)
        token.cancel()
    }

    @Test("Cancelling real in-flight work still dispatches its cancellationIntent")
    @MainActor
    func inFlightCancellationStillRollsBack() {
        let vm = ViewModel(LoadMachine(), run: { _ in try await Task.sleep(for: .seconds(30)) })
        vm.send(.load)
        vm.cancel(.load)
        #expect(vm.phase == .cancelled)
        #expect(vm.inFlightWork.isEmpty)
    }

    @Test(".mainActor work runs on the main actor through onMainActor")
    @MainActor
    func mainActorWorkIsIsolated() async {
        struct HapticMachine: StateMachine {
            struct State: Hashable, Sendable {
                var played = false
            }

            enum Intent: Hashable, Sendable {
                case play, played
            }

            typealias Work = AsyncWork<String, Intent>
            let initialState = State()

            func reduce(_ state: inout State, intent: Intent) -> [Work] {
                switch intent {
                case .play:
                    return [.mainActor("haptic", onComplete: .played)]
                case .played:
                    state.played = true
                    return []
                }
            }
        }

        let vm = ViewModel(
            HapticMachine(),
            onMainActor: { _ in MainActor.assertIsolated() },
            run: { _ in Issue.record(".mainActor work must not run on the background handler") }
        )
        await vm.send(.play).wait()
        #expect(vm.played)
    }

    // MARK: SharedBox & navigation

    @Test("SharedBox persists and publishes concurrent mutations in mutation order")
    func sharedBoxKeepsMutationOrder() async {
        let backend = RecordingBackend()
        let box = SharedBox(wrappedValue: 0, backend: backend)
        let workers = 8
        let perWorker = 250
        let total = workers * perWorker

        let reader = Task {
            var seen: [Int] = []
            for await value in box.values {
                seen.append(value)
                if value == total { break }
            }
            return seen
        }
        await Task.yield()

        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<workers {
                group.addTask {
                    for _ in 0..<perWorker {
                        box.mutate { $0 += 1 }
                    }
                }
            }
        }

        #expect(box.value == total)
        #expect(backend.lastSaved == total) // the newest value is what ended up persisted
        let seen = await reader.value
        #expect(seen.last == total)
        #expect(zip(seen, seen.dropFirst()).allSatisfy { $0 < $1 }) // never out of order
    }

    @Test("NavigationPathState identity includes the ID counter, so proofs never merge stacks that push differently")
    func navigationPathStateIdentityIncludesIDCounter() {
        var direct = NavigationPathState<String>()
        direct.push("home")

        var detoured = NavigationPathState<String>()
        detoured.push("home")
        detoured.push("detail")
        detoured.pop()

        // Same visible entries, but the next push mints a different ID in each, so they are different states.
        #expect(direct.entries == detoured.entries)
        #expect(direct != detoured)
        #expect(direct.push("settings") != detoured.push("settings"))

        // IDs are never reused, so stale references to the popped screen cannot alias a new one.
        #expect(detoured.entries.last?.id != StackElementID(1))
    }
}

// MARK: - Proof engine and TestDriver agree with the runtime

@Suite("Proof engine and TestDriver mirror runtime work semantics")
struct RuntimeParityTests {
    @Test("Verifier honours a composed child's cancel-previous group, like ViewModel does")
    func verifierSeesComposedCancelGroup() {
        let result = makeComposedSearchApp().verify {
            allow(.search(.queryChanged("a"))).upTo(1)
            allow(.search(.queryChanged("b"))).upTo(1)
            // A superseded search is cancelled, so the newest result always belongs to the current query.
            always("latest result matches the query") { state in
                state.search.results.count < 2 || state.search.results.last == state.search.query
            }
        }
        #expect(result.passed, "\(result.report)")
    }

    @Test("TestDriver delivers the branching outcome chosen by onBranch")
    @MainActor
    func driverDeliversChosenBranch() async throws {
        let driver = TestDriver(CheckoutMachine(), onBranch: { _ in .result(.declined) }, run: { _ in })
        try await driver.send(.pay) { $0.status = "paying" }
        try await driver.receive(.result(.declined)) { $0.status = "declined" }
        try await driver.finish()
    }

    @Test("TestClock.waitForSleepers makes advancing past a detached sleeper deterministic")
    func waitForSleepersIsDeterministic() async {
        for _ in 0..<200 {
            let clock = TestClock()
            let woke = OSAllocatedUnfairLock(initialState: false)
            let sleeper = Task.detached {
                try? await clock.sleep(for: .milliseconds(300))
                woke.withLock { $0 = true }
            }
            await clock.waitForSleepers()
            #expect(clock.pendingSleepCount == 1)
            await clock.advance(by: .milliseconds(300))
            await sleeper.value
            #expect(woke.withLock { $0 })
            #expect(clock.now == .milliseconds(300))
        }
    }

    @Test("Two identical streams in flight each get their own emission budget in proofs")
    func identicalStreamsHaveSeparateEmissionBudgets() {
        let result = TickerMachine().verify {
            allow(.subscribe).upTo(2)
            maxStreamEmissions(2)
            mustReach("both streams emitted twice", \.ticks == 4)
            never("no more than the budget", \.ticks > 4)
        }
        #expect(result.passed, "\(result.report)")
    }

    #if canImport(SwiftUI)
        @Test("Dismissing an alert does not clear a different alert that replaced it")
        @MainActor
        func dismissalKeepsReplacementAlert() {
            let storage = OSAllocatedUnfairLock<String?>(initialState: "first")
            let item = Binding<String?>(
                get: { storage.withLock { $0 } },
                set: { newValue in storage.withLock { $0 = newValue } }
            )

            // The binding SwiftUI holds while "first" is on screen.
            let whileFirstShown = dismissalBinding(for: item)
            #expect(whileFirstShown.wrappedValue)

            // A button action presents a second alert, then SwiftUI reports the first one dismissed.
            item.wrappedValue = "second"
            whileFirstShown.wrappedValue = false
            #expect(item.wrappedValue == "second")

            // Dismissing the alert that is actually on screen still clears it.
            let whileSecondShown = dismissalBinding(for: item)
            whileSecondShown.wrappedValue = false
            #expect(item.wrappedValue == nil)
        }
    #endif

    @Test("Fire-and-forget work (no outcomes) leaves the in-flight bag in proofs, as it does at runtime")
    func fireAndForgetWorkFinishes() {
        let result = FireAndForgetMachine().verify {
            allow(.log).upTo(1)
        }
        #expect(result.passed, "\(result.report)")
        // Init, logged with the work in flight, logged with the work finished.
        #expect(result.statistics.distinctStates == 3)
    }
}

private struct FireAndForgetMachine: StateMachine {
    struct State: Hashable, Sendable {
        var logged = false
    }

    enum Intent: Hashable, Sendable {
        case log
    }

    typealias Work = AsyncWork<String, Intent>
    let initialState = State()

    func reduce(_ state: inout State, intent _: Intent) -> [Work] {
        state.logged = true
        return [Work(operation: "analytics", kind: .branching(outcomes: []))]
    }
}

private struct TickerMachine: StateMachine {
    struct State: Hashable, Sendable {
        var ticks = 0
    }

    enum Intent: Hashable, Sendable {
        case subscribe, tick
    }

    typealias Work = AsyncWork<String, Intent>
    let initialState = State()

    func reduce(_ state: inout State, intent: Intent) -> [Work] {
        switch intent {
        case .subscribe:
            return [.stream("ticker", emits: [.tick])]
        case .tick:
            state.ticks += 1
            return []
        }
    }
}
