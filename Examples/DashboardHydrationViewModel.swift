import Foundation
import Verity

/// Complex real-world MVI example:
/// Hydrating a dashboard screen concurrently from 3 independent data sources
/// (Profile [critical], Orders [optional], Recommendations [optional]),
/// with user-controlled filtering on a background thread, partial/blocking error handling,
/// targeted retry of failed sources, pull-to-refresh generation guards, and intent cancellation.
///
/// Proofs for this machine (with each intent budgeted via `.upTo`) live in
/// `Tests/VerityTests/DashboardHydrationTests.swift`, which mirrors this file. Unbudgeted, its state space
/// exceeds the default `maxStates`, and a truncated run is not a proof.
///
/// It is also
/// and directly runnable in SwiftUI via `ViewModel(DashboardHydrationMachine()) { ... }`.
public struct DashboardHydrationMachine: StateMachine {
    // MARK: - Domain Types

    public enum DataSource: String, CaseIterable, Hashable, Sendable {
        case profile // Critical: failure blocks the screen
        case orders // Non-critical: failure shows inline degraded banner + retry
        case recommendations // Non-critical: failure shows inline degraded banner + retry

        public var isCritical: Bool {
            self == .profile
        }
    }

    public enum Filter: String, CaseIterable, Hashable, Sendable {
        case all
        case activeOnly
    }

    public enum SourceStatus: Hashable, Sendable {
        case idle
        case loading(generation: Int)
        case loaded(generation: Int)
        case failed(generation: Int)

        public var isLoading: Bool {
            if case .loading = self { return true }
            return false
        }

        public var isLoaded: Bool {
            if case .loaded = self { return true }
            return false
        }

        public var isFailed: Bool {
            if case .failed = self { return true }
            return false
        }
    }

    public enum ScreenPhase: String, Hashable, Sendable {
        case idle
        case loading // Critical data (profile) not loaded yet and hydration active
        case hydratingDetails // Profile loaded; secondary sources still streaming in
        case blockingError // Critical source (profile) failed
        case ready // All 3 sources loaded
        case partial // Profile loaded, but >=1 secondary source failed or was cancelled
    }

    public struct FilteredSnapshot: Hashable, Sendable {
        public let filter: Filter
        public let dataEpoch: Int

        public init(filter: Filter, dataEpoch: Int) {
            self.filter = filter
            self.dataEpoch = dataEpoch
        }
    }

    // MARK: - State

    public struct State: Hashable, Sendable {
        public var profile: SourceStatus = .idle
        public var orders: SourceStatus = .idle
        public var recommendations: SourceStatus = .idle

        /// Incremented on every full hydration / pull-to-refresh to reject stale network responses.
        public var hydrationGeneration: Int = 0
        /// Incremented whenever any source payload updates so background filtering never outputs stale data.
        public var dataEpoch: Int = 0

        public var selectedFilter: Filter = .all
        public var activeFilterToken: Int = 0
        public var isFiltering: Bool = false
        public var filteredView: FilteredSnapshot?

        public init() {}

        public func status(for source: DataSource) -> SourceStatus {
            switch source {
            case .profile: profile
            case .orders: orders
            case .recommendations: recommendations
            }
        }

        public mutating func setStatus(_ status: SourceStatus, for source: DataSource) {
            switch source {
            case .profile: profile = status
            case .orders: orders = status
            case .recommendations: recommendations = status
            }
        }

        public var isHydrating: Bool {
            profile.isLoading || orders.isLoading || recommendations.isLoading
        }

        public var failedSources: Set<DataSource> {
            var set: Set<DataSource> = []
            for s in DataSource.allCases where status(for: s).isFailed {
                set.insert(s)
            }
            return set
        }

        public var screenPhase: ScreenPhase {
            if profile.isFailed { return .blockingError }
            if !profile.isLoaded {
                return isHydrating ? .loading : .idle
            }
            if orders.isLoaded, recommendations.isLoaded {
                return .ready
            }
            if !failedSources.isEmpty { return .partial }
            return isHydrating ? .hydratingDetails : .partial
        }
    }

    // MARK: - Intents & Effects

    public enum Intent: Hashable, Sendable {
        // User intents
        case hydrate
        case retryFailed
        case selectFilter(Filter)
        case cancelHydration

        // Async effect completions
        case sourceLoaded(source: DataSource, generation: Int)
        case sourceFailed(source: DataSource, generation: Int)
        case filterComputed(filter: Filter, dataEpoch: Int, token: Int)
    }

    public enum Work: Hashable, Sendable {
        case fetch(source: DataSource, generation: Int)
        case computeFilter(filter: Filter, dataEpoch: Int, token: Int)
    }

    // MARK: - Configuration (bounds for finite-state verification)

    public let initialState = State()
    private let maxGenerations: Int
    private let maxFilterTokens: Int

    public init(maxGenerations: Int = 2, maxFilterTokens: Int = 3) {
        self.maxGenerations = maxGenerations
        self.maxFilterTokens = maxFilterTokens
    }

    // MARK: - Pure Reducer

    public func reduce(_ state: inout State, intent: Intent) -> [Work] {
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
            // Only compute filtered view if we have hydrated profile data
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
            if state.isFiltering {
                state.isFiltering = false
                state.filteredView = nil
            }
            return []

        case .sourceLoaded(let source, let gen):
            // Reject stale response from a previous hydration generation or cancelled load
            guard gen == state.hydrationGeneration, state.status(for: source) == .loading(generation: gen) else {
                return []
            }
            state.setStatus(.loaded(generation: gen), for: source)
            state.dataEpoch += 1
            // Whenever profile is loaded, recompute filtered projection on background thread
            if state.profile.isLoaded {
                return scheduleFilter(&state)
            }
            return []

        case .sourceFailed(let source, let gen):
            guard gen == state.hydrationGeneration, state.status(for: source) == .loading(generation: gen) else {
                return []
            }
            state.setStatus(.failed(generation: gen), for: source)
            // If critical profile fails, clear stale filtered view and stop filtering
            if source.isCritical {
                state.filteredView = nil
                state.isFiltering = false
            }
            return []

        case .filterComputed(let filter, let epoch, let token):
            // Guard against stale filter output (old token, old data epoch, old filter, or blocking error)
            guard token == state.activeFilterToken,
                  epoch == state.dataEpoch,
                  filter == state.selectedFilter,
                  state.profile.isLoaded else {
                return []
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

    // MARK: - Concurrency & Cancellation Policy

    public func shouldCancel(_ work: Work, on intent: Intent, state: State) -> Bool {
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

    public func cancellationIntent(for intent: Intent) -> Intent? {
        intent == .hydrate ? .cancelHydration : nil
    }

    public func executor(for work: Work) -> Executor {
        switch work {
        case .fetch:
            .background(priority: .userInitiated)
        case .computeFilter:
            // Heavy client-side filtering/sorting always runs off @MainActor
            .background(priority: .userInitiated)
        }
    }

    // MARK: - Formal Verification Contract

    public func userIntents(in state: State) -> [Intent] {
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

    public func outcomes(of work: Work) -> [Intent] {
        switch work {
        case .fetch(let source, let gen):
            [.sourceLoaded(source: source, generation: gen), .sourceFailed(source: source, generation: gen)]
        case .computeFilter(let filter, let epoch, let token):
            [.filterComputed(filter: filter, dataEpoch: epoch, token: token)]
        }
    }

    public var invariants: [Invariant<State>] {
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

    public var liveness: [Liveness<State>] {
        [
            .leadsTo("hydrationAlwaysSettles", from: { $0.isHydrating }, to: { !$0.isHydrating }),
            .leadsTo("filteringAlwaysSettles", from: { $0.isFiltering }, to: { !$0.isFiltering }),
        ]
    }
}

/*
 // SwiftUI Usage:
 struct DashboardView: View {
     @State private var viewModel = ViewModel(DashboardHydrationMachine()) { work in
         switch work {
         case .fetch(let source, let gen):
             do {
                 try await api.load(source)
                 return .sourceLoaded(source: source, generation: gen)
             } catch {
                 return .sourceFailed(source: source, generation: gen)
             }
         case .computeFilter(let filter, let epoch, let token):
             // Runs automatically off @MainActor on a background thread!
             await filterEngine.indexAndFilter(filter: filter, epoch: epoch)
             return .filterComputed(filter: filter, dataEpoch: epoch, token: token)
         }
     }

     var body: some View {
         VStack {
             Picker("Filter", selection: Binding(
                 get: { viewModel.selectedFilter },
                 set: { viewModel.send(.selectFilter($0)) }
             )) {
                 Text("All").tag(DashboardHydrationMachine.Filter.all)
                 Text("Active").tag(DashboardHydrationMachine.Filter.activeOnly)
             }

             switch viewModel.screenPhase {
             case .idle, .loading:
                 ProgressView("Hydrating...")
             case .blockingError:
                 Button("Retry Profile") { viewModel.send(.retryFailed) }
             case .partial:
                 Banner("Some sections failed to load") { viewModel.send(.retryFailed) }
                 DashboardContent(isFiltering: viewModel.isFiltering)
             case .ready:
                 DashboardContent(isFiltering: viewModel.isFiltering)
             }
         }
         .task {
             let handle = viewModel.send(.hydrate)
             await handle.wait()
         }
     }
 }
 */
