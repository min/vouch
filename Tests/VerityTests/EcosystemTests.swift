import Foundation
import os
import Testing
import Verity
import VerityTesting

// MARK: - Test Service Key

private enum GreetingServiceKey: ServiceKey {
    static let liveValue: String = "live-hello"
    static let testValue: String = "test-hello"
}

private enum DefaultFallbackServiceKey: ServiceKey {
    static let liveValue: Int = 42
}

private extension ServiceValues {
    var greeting: String {
        get { self[GreetingServiceKey.self] }
        set { self[GreetingServiceKey.self] = newValue }
    }

    var fallbackNumber: Int {
        get { self[DefaultFallbackServiceKey.self] }
        set { self[DefaultFallbackServiceKey.self] = newValue }
    }
}

private struct ServiceConsumer: Sendable {
    @Service(\.greeting) var greeting
    @Service(\.fallbackNumber) var fallbackNumber
    @Service(\.clock) var clock
}

// MARK: - Sample Machine for Instrumentation & TestDriver

private struct ProfileMachine: StateMachine {
    struct State: Hashable, Sendable {
        var name = "Guest"
        var isLoading = false
        var failed = false
        @ProofIgnored var debugTag = ""
    }

    enum Intent: Hashable, Sendable {
        case load
        case loaded(String)
        case loadFailed
    }

    enum Operation: Hashable, Sendable {
        case fetchProfile
    }

    typealias Work = AsyncWork<Operation, Intent>
    let initialState = State()

    func reduce(_ state: inout State, intent: Intent) -> [Work] {
        switch intent {
        case .load:
            guard !state.isLoading else { return [] }
            state.isLoading = true
            state.failed = false
            return [
                .throwing(
                    .fetchProfile,
                    onSuccess: .loaded("Min"),
                    onFailure: .loadFailed,
                    cancelGroup: "profile",
                    cancelsPrevious: true
                ),
            ]
        case .loaded(let name):
            state.isLoading = false
            state.name = name
            return []
        case .loadFailed:
            state.isLoading = false
            state.failed = true
            return []
        }
    }

    var invariants: [Invariant<State>] {
        [Invariant("neverBothLoadingAndFailed") { !($0.isLoading && $0.failed) }]
    }
}

@Suite("App Ecosystem (Services DI, SharedBox, Instrumentation, TestDriver)")
struct EcosystemTests {
    @Test("@Service and withServices provide task-isolated live/test dependency injection")
    func servicesDependencyInjection() async {
        let consumer = ServiceConsumer()
        #expect(consumer.greeting == "test-hello")
        #expect(consumer.fallbackNumber == 42)
        #expect(consumer.clock is ImmediateClock)

        // Sync override
        let overridden = withServices { services in
            services.greeting = "preview-hello"
            services.fallbackNumber = 99
        } operation: {
            (consumer.greeting, consumer.fallbackNumber)
        }
        #expect(overridden.0 == "preview-hello")
        #expect(overridden.1 == 99)
        #expect(consumer.greeting == "test-hello")

        // Async override propagates across child Tasks
        let asyncResult = await withServices { services in
            services.greeting = "async-hello"
            services.clock = TestClock()
        } operation: {
            await Task {
                (consumer.greeting, consumer.clock is TestClock)
            }.value
        }
        #expect(asyncResult.0 == "async-hello")
        #expect(asyncResult.1 == true)

        // Explicit live-mode container uses liveValue
        let liveServices = ServiceValues(useTestValues: false)
        #expect(liveServices.greeting == "live-hello")
        #expect(liveServices.clock is LiveClock)
    }

    @Test("SharedBox persists via InMemory, UserDefaults, and FilePersistence and streams distinct updates")
    func sharedBoxAndPersistence() async {
        // 1. InMemory + reactive stream
        let box = SharedBox(wrappedValue: 1)
        #expect(box.value == 1)

        var iterator = box.values.makeAsyncIterator()
        let first = await iterator.next()
        #expect(first == 1)

        // No-op write should not emit duplicate; real change emits 2
        box.value = 1
        box.mutate { $0 += 1 }
        let second = await iterator.next()
        #expect(second == 2)
        #expect(box.value == 2)

        // 2. UserDefaultsPersistence
        let suite = "com.verity.test.\(UUID().uuidString)"
        let udBackend = UserDefaultsPersistence<String>(key: "theme", suiteName: suite)
        let udBox1 = SharedBox(wrappedValue: "light", backend: udBackend)
        udBox1.value = "dark"
        let udBox2 = SharedBox(wrappedValue: "light", backend: udBackend)
        #expect(udBox2.value == "dark")
        UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)

        // 3. FilePersistence
        let fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("verity-shared-\(UUID().uuidString)")
            .appendingPathComponent("prefs.json")
        let fileBackend = FilePersistence<[String]>(url: fileURL)
        let fileBox1 = SharedBox(wrappedValue: [], backend: fileBackend)
        fileBox1.mutate { $0.append("swift") }
        let fileBox2 = SharedBox(wrappedValue: [], backend: fileBackend)
        #expect(fileBox2.value == ["swift"])
        try? FileManager.default.removeItem(at: fileURL.deletingLastPathComponent())
    }

    @Test("LoggingStateMachine (.printChanges) and SignpostStateMachine (.signpost) wrap cleanly")
    func instrumentationWrappers() {
        let logs = OSAllocatedUnfairLock(initialState: [String]())
        let wrapped = ProfileMachine()
            .signpost(subsystem: "com.verity.tests", category: "Profile")
            .printChanges("Profile") { message in
                logs.withLock { $0.append(message) }
            }

        var state = wrapped.initialState
        let work = wrapped.reduce(&state, intent: .load)
        #expect(work.count == 1)
        // Duplicate load produces no state change
        _ = wrapped.reduce(&state, intent: .load)
        _ = wrapped.reduce(&state, intent: .loaded("Min"))

        let captured = logs.withLock { $0 }
        #expect(captured.count == 3)
        #expect(captured[0].contains("isLoading: false -> true"))
        #expect(captured[0].contains("work: [fetchProfile]"))
        #expect(captured[1].contains("(no state changes)"))
        #expect(captured[2].contains("name: Guest -> Min"))

        // Wrapper forwards invariants, outcomes, executor, cancellation
        #expect(wrapped.invariants.count == 1)
        #expect(wrapped.outcomes(of: work[0]).count == 2)
        #expect(wrapped.executor(for: work[0]) == .background(priority: nil))
        #expect(!wrapped.shouldCancel(work[0], on: .load, state: state))
        #expect(wrapped.cancellationIntent(for: .load) == nil)
        #expect(wrapped.userIntents(in: state).isEmpty)
        #expect(wrapped.liveness.isEmpty)
    }

    @Test("TestDriver runs deterministic send/receive/finish scenarios and reports clear diffs on mismatch")
    @MainActor
    func driverScenariosAndFailures() async throws {
        struct Boom: Error {}

        // 1. Happy path: send -> receive -> finish
        let driver = TestDriver(ProfileMachine()) { op in
            if op == .fetchProfile {
                return
            }
        }
        try await driver.send(.load) { state in
            state.isLoading = true
        }
        try await driver.receive(.loaded("Min")) { state in
            state.isLoading = false
            state.name = "Min"
        }
        try await driver.finish()

        // 2. Failure path: throwing operation routes to .loadFailed
        let failDriver = TestDriver(ProfileMachine()) { _ in
            throw Boom()
        }
        try await failDriver.send(.load) { state in
            state.isLoading = true
        }
        try await failDriver.receive(.loadFailed) { state in
            state.isLoading = false
            state.failed = true
        }
        try await failDriver.finish()

        // 3. State mismatch throws clear field-level diff
        let mismatchDriver = TestDriver(ProfileMachine()) { _ in }
        do {
            try await mismatchDriver.send(.load) { state in
                state.name = "Wrong"
            }
            Issue.record("Expected TestDriverFailure on state mismatch")
        } catch let err as TestDriverFailure {
            #expect(err.description.contains("State mismatch"))
            #expect(err.description.contains("isLoading"))
        }
        await mismatchDriver.cancelAllWork()

        // 4. Unexpected intent & unasserted intent at finish()
        let unassertedDriver = TestDriver(ProfileMachine()) { _ in }
        try await unassertedDriver.send(.load) { $0.isLoading = true }
        do {
            try await unassertedDriver.finish()
            Issue.record("Expected TestDriverFailure for unasserted received intent")
        } catch let err as TestDriverFailure {
            #expect(err.description.contains("Unasserted received intents"))
        }

        // 5. Unexpected intent mismatch on receive() & empty queue error
        let wrongIntentDriver = TestDriver(ProfileMachine()) { _ in }
        try await wrongIntentDriver.send(.load) { $0.isLoading = true }
        do {
            try await wrongIntentDriver.receive(.loadFailed)
            Issue.record("Expected TestDriverFailure for unexpected intent")
        } catch let err as TestDriverFailure {
            #expect(err.description.contains("Received unexpected intent"))
        }
        do {
            try await wrongIntentDriver.receive(.loadFailed)
            Issue.record("Expected TestDriverFailure when queue is empty and no work is in flight")
        } catch let err as TestDriverFailure {
            #expect(err.description.contains("no work is in flight"))
        }
    }
}
