import Foundation
import Testing
import Verity
import VerityTesting

/// Multi-source dashboard hydration + background filtering + partial/blocking error handling.
/// Mirrors `Examples/DashboardHydrationViewModel.swift` with configurable fault injection for testing.
private struct DashboardMachine: StateMachine {
    enum DataSource: String, CaseIterable, Hashable, Sendable {
        case profile, orders, recommendations
        var isCritical: Bool {
            self == .profile
        }
    }

    enum Filter: String, CaseIterable, Hashable, Sendable {
        case all, activeOnly
    }

    enum SourceStatus: Hashable, Sendable {
        case idle
        case loading(generation: Int)
        case loaded(generation: Int)
        case failed(generation: Int)

        var isLoading: Bool {
            if case .loading = self { return true }; return false
        }

        var isLoaded: Bool {
            if case .loaded = self { return true }; return false
        }

        var isFailed: Bool {
            if case .failed = self { return true }; return false
        }
    }

    enum ScreenPhase: String, Hashable, Sendable {
        case idle, loading, hydratingDetails, blockingError, ready, partial
    }

    struct FilteredSnapshot: Hashable, Sendable {
        let filter: Filter
        let dataEpoch: Int
    }

    struct State: Hashable, Sendable {
        var profile: SourceStatus = .idle
        var orders: SourceStatus = .idle
        var recommendations: SourceStatus = .idle

        var hydrationGeneration: Int = 0
        var dataEpoch: Int = 0

        var selectedFilter: Filter = .all
        var activeFilterToken: Int = 0
        var isFiltering: Bool = false
        var filteredView: FilteredSnapshot?

        func status(for source: DataSource) -> SourceStatus {
            switch source {
            case .profile: profile
            case .orders: orders
            case .recommendations: recommendations
            }
        }

        mutating func setStatus(_ status: SourceStatus, for source: DataSource) {
            switch source {
            case .profile: profile = status
            case .orders: orders = status
            case .recommendations: recommendations = status
            }
        }

        var isHydrating: Bool {
            profile.isLoading || orders.isLoading || recommendations.isLoading
        }

        var failedSources: Set<DataSource> {
            Set(DataSource.allCases.filter { status(for: $0).isFailed })
        }

        var screenPhase: ScreenPhase {
            if profile.isFailed { return .blockingError }
            if !profile.isLoaded { return isHydrating ? .loading : .idle }
            if orders.isLoaded && recommendations.isLoaded { return .ready }
            if !failedSources.isEmpty { return .partial }
            return isHydrating ? .hydratingDetails : .partial
        }
    }

    enum Intent: Hashable, Sendable {
        case hydrate
        case retryFailed
        case selectFilter(Filter)
        case cancelHydration
        case sourceLoaded(source: DataSource, generation: Int)
        case sourceFailed(source: DataSource, generation: Int)
        case filterComputed(filter: Filter, dataEpoch: Int, token: Int)
    }

    enum Work: Hashable, Sendable {
        case fetch(source: DataSource, generation: Int)
        case computeFilter(filter: Filter, dataEpoch: Int, token: Int)
    }

    let initialState = State()
    let maxGenerations: Int
    let maxFilterTokens: Int
    /// Fault injection flag for testing: when true, forgets to check `dataEpoch` when a background filter finishes.
    let omitDataEpochGuard: Bool

    init(maxGenerations: Int = 1, maxFilterTokens: Int = 4, omitDataEpochGuard: Bool = false) {
        self.maxGenerations = maxGenerations
        self.maxFilterTokens = maxFilterTokens
        self.omitDataEpochGuard = omitDataEpochGuard
    }

    func reduce(_ state: inout State, intent: Intent) -> [Work] {
        switch intent {
        case .hydrate:
            state.hydrationGeneration += 1
            let gen = state.hydrationGeneration
            state.profile = .loading(generation: gen)
            state.orders = .loading(generation: gen)
            state.recommendations = .loading(generation: gen)
            state.isFiltering = false
            state.filteredView = nil
            return [
                .fetch(source: .profile, generation: gen),
                .fetch(source: .orders, generation: gen),
                .fetch(source: .recommendations, generation: gen),
            ]

        case .retryFailed:
            let failed = DataSource.allCases.filter { state.status(for: $0).isFailed }
            guard !failed.isEmpty else { return [] }
            let gen = state.hydrationGeneration
            var work: [Work] = []
            for source in failed {
                state.setStatus(.loading(generation: gen), for: source)
                work.append(.fetch(source: source, generation: gen))
            }
            return work

        case .selectFilter(let filter):
            guard filter != state.selectedFilter else { return [] }
            state.selectedFilter = filter
            guard state.profile.isLoaded else {
                state.filteredView = nil
                state.isFiltering = false
                return []
            }
            return scheduleFilter(&state)

        case .cancelHydration:
            for source in DataSource.allCases where state.status(for: source).isLoading {
                state.setStatus(.idle, for: source)
            }
            // If a filter computation was mid-flight when cancelled, clear stale snapshot
            if state.isFiltering {
                state.isFiltering = false
                state.filteredView = nil
            }
            return []

        case .sourceLoaded(let source, let gen):
            guard gen == state.hydrationGeneration, state.status(for: source) == .loading(generation: gen) else {
                return []
            }
            state.setStatus(.loaded(generation: gen), for: source)
            state.dataEpoch += 1
            if state.profile.isLoaded {
                return scheduleFilter(&state)
            }
            return []

        case .sourceFailed(let source, let gen):
            guard gen == state.hydrationGeneration, state.status(for: source) == .loading(generation: gen) else {
                return []
            }
            state.setStatus(.failed(generation: gen), for: source)
            if source.isCritical {
                state.filteredView = nil
                state.isFiltering = false
            }
            return []

        case .filterComputed(let filter, let epoch, let token):
            if omitDataEpochGuard {
                guard filter == state.selectedFilter, state.profile.isLoaded else { return [] }
            } else {
                guard token == state.activeFilterToken,
                      epoch == state.dataEpoch,
                      filter == state.selectedFilter,
                      state.profile.isLoaded else {
                    return []
                }
            }
            state.isFiltering = false
            state.filteredView = FilteredSnapshot(filter: filter, dataEpoch: epoch)
            return []
        }
    }

    private func scheduleFilter(_ state: inout State) -> [Work] {
        state.activeFilterToken += 1
        state.isFiltering = true
        return [
            .computeFilter(filter: state.selectedFilter, dataEpoch: state.dataEpoch, token: state.activeFilterToken),
        ]
    }

    func shouldCancel(_ work: Work, on intent: Intent, state: State) -> Bool {
        switch (work, intent) {
        case (.fetch(_, let gen), .hydrate):
            gen < state.hydrationGeneration
        case (.fetch, .cancelHydration):
            true
        case (.computeFilter, .hydrate), (.computeFilter, .cancelHydration):
            true
        case (.computeFilter(_, _, let tok), .selectFilter):
            tok < state.activeFilterToken
        case (.computeFilter(_, _, let tok), .sourceLoaded):
            tok < state.activeFilterToken
        case (.computeFilter, .sourceFailed(let source, _)) where source.isCritical:
            true
        default:
            false
        }
    }

    func cancellationIntent(for intent: Intent) -> Intent? {
        intent == .hydrate ? .cancelHydration : nil
    }

    func executor(for work: Work) -> Executor {
        .background(priority: .userInitiated)
    }

    func userIntents(in state: State) -> [Intent] {
        var intents: [Intent] = []
        if state.hydrationGeneration < maxGenerations, !state.isHydrating {
            intents.append(.hydrate)
        }
        if !state.failedSources.isEmpty, !state.isHydrating {
            intents.append(.retryFailed)
        }
        if state.activeFilterToken < maxFilterTokens {
            for f in Filter.allCases where f != state.selectedFilter {
                intents.append(.selectFilter(f))
            }
        }
        return intents
    }

    func outcomes(of work: Work) -> [Intent] {
        switch work {
        case .fetch(let source, let gen):
            [.sourceLoaded(source: source, generation: gen), .sourceFailed(source: source, generation: gen)]
        case .computeFilter(let filter, let epoch, let token):
            [.filterComputed(filter: filter, dataEpoch: epoch, token: token)]
        }
    }

    var invariants: [Invariant<State>] {
        [
            Invariant("criticalFailureAlwaysBlocksScreen") { state in
                !state.profile.isFailed || (state.screenPhase == .blockingError && state.filteredView == nil)
            },
            Invariant("readyRequiresAllSourcesLoaded") { state in
                state.screenPhase != .ready
                    || (state.profile.isLoaded && state.orders.isLoaded && state.recommendations.isLoaded)
            },
            Invariant("settledFilterMatchesSelectionAndDataEpoch") { state in
                guard !state.isFiltering, let view = state.filteredView else { return true }
                return view.filter == state.selectedFilter && view.dataEpoch == state.dataEpoch
            },
            Invariant("neverDisplayFilteredDataWithoutProfile") { state in
                state.filteredView == nil || state.profile.isLoaded
            },
            Invariant("noFilteringDuringBlockingError") { state in
                state.screenPhase != .blockingError || !state.isFiltering
            },
        ]
    }

    var liveness: [Liveness<State>] {
        [
            .leadsTo("hydrationAlwaysSettles", from: { $0.isHydrating }, to: { !$0.isHydrating }),
            .leadsTo("filteringAlwaysSettles", from: { $0.isFiltering }, to: { !$0.isFiltering }),
        ]
    }
}

private actor FaultyBackend {
    var ordersShouldFailOnce = true

    func fetch(_ source: DashboardMachine.DataSource) async throws {
        try await Task.sleep(for: .milliseconds(10))
        if source == .orders, ordersShouldFailOnce {
            ordersShouldFailOnce = false
            throw CancellationError()
        }
    }
}

@Suite("Multi-Source Dashboard Hydration, Filtering & Error Handling Tests")
struct DashboardHydrationTests {
    @Test("Formally proves multi-source hydration + filtering + error handling + cancellation races")
    func provesDashboardHydrationSafeAndLive() {
        let machine = DashboardMachine(maxGenerations: 1, maxFilterTokens: 4)
        let result = machine.verify(options: VerificationOptions(allowCancelRaces: true))
        #expect(result.passed, "\(result.report)")
        #expect(result.statistics.distinctStates > 50)
    }

    @Test("Catches stale background filter overwriting fresher data when dataEpoch guard is omitted")
    func catchesStaleFilterEpochRace() throws {
        let buggy = DashboardMachine(maxGenerations: 1, maxFilterTokens: 4, omitDataEpochGuard: true)
        let result = buggy.verify(options: VerificationOptions(allowCancelRaces: true))

        #expect(!result.passed)
        let ce = try #require(result.counterexample)
        #expect(ce.kind == .invariant)
        #expect(ce.propertyName == "settledFilterMatchesSelectionAndDataEpoch")
    }

    @Test(
        "Live ViewModel hydrates 3 sources in parallel, degrades on partial failure, recovers on retry, and filters on background"
    )
    @MainActor
    func liveMultiSourceHydrationAndRecovery() async {
        let backend = FaultyBackend()

        let vm = ViewModel(DashboardMachine()) { work in
            switch work {
            case .fetch(let source, let gen):
                do {
                    try await backend.fetch(source)
                    return .sourceLoaded(source: source, generation: gen)
                } catch {
                    return .sourceFailed(source: source, generation: gen)
                }
            case .computeFilter(let filter, let epoch, let token):
                try? await Task.sleep(for: .milliseconds(5))
                return .filterComputed(filter: filter, dataEpoch: epoch, token: token)
            }
        }

        // 1. Initial hydration: profile + recommendations succeed, orders fails once -> .partial phase
        vm.send(.hydrate)
        #expect(vm.screenPhase == .loading)
        await vm.waitForWork()

        #expect(vm.screenPhase == .partial)
        #expect(vm.failedSources == [.orders])
        #expect(vm.filteredView == DashboardMachine.FilteredSnapshot(filter: .all, dataEpoch: vm.dataEpoch))

        // 2. User switches filter while in partial state -> background re-filter updates snapshot
        vm.send(.selectFilter(.activeOnly))
        await vm.waitForWork()
        #expect(vm.selectedFilter == .activeOnly)
        #expect(vm.filteredView?.filter == .activeOnly)

        // 3. User retries failed sources -> orders loads, screen transitions to .ready, filter re-runs for new epoch
        vm.send(.retryFailed)
        await vm.waitForWork()
        #expect(vm.screenPhase == .ready)
        #expect(vm.failedSources.isEmpty)
        #expect(vm.filteredView == DashboardMachine.FilteredSnapshot(filter: .activeOnly, dataEpoch: vm.dataEpoch))
    }
}
