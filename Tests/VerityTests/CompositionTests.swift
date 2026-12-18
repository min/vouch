import Testing
import Verity
import VerityTesting

// MARK: - Independent Child Features

private struct AuthFeature: StateMachine {
    struct State: Hashable, Sendable {
        var isLoggedIn: Bool = true
    }

    enum Intent: Hashable, Sendable {
        case tapLogout
        case tapLogin
    }

    let initialState = State()

    func reduce(_ state: inout State, intent: Intent) -> [Never] {
        switch intent {
        case .tapLogout:
            state.isLoggedIn = false
            return []
        case .tapLogin:
            state.isLoggedIn = true
            return []
        }
    }

    func userIntents(in state: State) -> [Intent] {
        state.isLoggedIn ? [.tapLogout] : []
    }
}

private struct ArticlesFeature: StateMachine {
    enum Phase: String, Hashable, Sendable { case idle, loading, loaded, failed }

    struct State: Hashable, Sendable {
        var phase: Phase = .idle
        var requestID: Int = 0
        var itemsLoaded: Bool = false
    }

    enum Intent: Hashable, Sendable {
        case tapRefresh
        case clear
        case fetchSucceeded(id: Int)
        case fetchFailed(id: Int)
    }

    enum Work: Hashable, Sendable {
        case fetchArticles(id: Int)
    }

    let initialState = State()

    func reduce(_ state: inout State, intent: Intent) -> [Work] {
        switch intent {
        case .tapRefresh:
            state.requestID += 1
            state.phase = .loading
            return [.fetchArticles(id: state.requestID)]
        case .clear:
            state.phase = .idle
            state.itemsLoaded = false
            return []
        case .fetchSucceeded(let id):
            guard id == state.requestID else { return [] }
            state.phase = .loaded
            state.itemsLoaded = true
            return []
        case .fetchFailed(let id):
            guard id == state.requestID else { return [] }
            state.phase = .failed
            return []
        }
    }

    func cancellationIntent(for intent: Intent) -> Intent? {
        intent == .tapRefresh ? .clear : nil
    }

    func userIntents(in state: State) -> [Intent] {
        state.requestID < 1 ? [.tapRefresh] : []
    }

    func outcomes(of work: Work) -> [Intent] {
        switch work {
        case .fetchArticles(let id):
            [.fetchSucceeded(id: id), .fetchFailed(id: id)]
        }
    }

    var invariants: [Invariant<State>] {
        [Invariant("loadedImpliesRequest") { !$0.itemsLoaded || $0.requestID > 0 }]
    }

    var liveness: [Liveness<State>] {
        [.leadsTo("loadingAlwaysSettles", from: { $0.phase == .loading }, to: { $0.phase != .loading })]
    }
}

// MARK: - Parent Composed App Domain

private struct AppState: Hashable, Sendable {
    var auth = AuthFeature.State()
    var articles = ArticlesFeature.State()
}

private enum AppIntent: Hashable, Sendable {
    case auth(AuthFeature.Intent)
    case articles(ArticlesFeature.Intent)
}

private enum AppWork: Hashable, Sendable {
    case articles(ArticlesFeature.Work)
}

private let authIntentLens = CaseLens<AppIntent, AuthFeature.Intent>(
    embed: AppIntent.auth,
    extract: { intent in
        if case .auth(let i) = intent { return i }; return nil
    }
)

private let articlesIntentLens = CaseLens<AppIntent, ArticlesFeature.Intent>(
    embed: AppIntent.articles,
    extract: { intent in
        if case .articles(let i) = intent { return i }; return nil
    }
)

private let articlesWorkLens = CaseLens<AppWork, ArticlesFeature.Work>(
    embed: AppWork.articles,
    extract: { work in
        if case .articles(let e) = work { return e }; return nil
    }
)

// MARK: - Composition Tests

@Suite("Composable StateMachine & ScopedViewModel Tests")
struct CompositionTests {
    @Test("Cross-feature verification catches Articles fetch completing after Auth logout")
    func catchesCrossFeatureLogoutRace() throws {
        // Naive composition: clears articles on logout, but forgets to cancel/block late fetch responses!
        let buggyApp = Compose<AppState, AppIntent, AppWork>(initialState: AppState()) {
            Scope(state: \.auth, intent: authIntentLens, label: "Auth", AuthFeature())
            Scope(
                state: \.articles, intent: articlesIntentLens, work: articlesWorkLens, label: "Articles",
                ArticlesFeature()
            )

            Reduce { state, intent in
                if case .auth(.tapLogout) = intent {
                    state.articles.phase = .idle
                    state.articles.itemsLoaded = false
                }
                return []
            }
        }
        .invariant("noArticlesWhenLoggedOut") { state in
            state.auth.isLoggedIn || !state.articles.itemsLoaded
        }

        let result = buggyApp.verify()
        #expect(!result.passed)
        let ce = try #require(result.counterexample)
        #expect(ce.kind == .invariant)
        #expect(ce.propertyName == "noArticlesWhenLoggedOut")
        #expect(ce.steps.last?.state.auth.isLoggedIn == false)
        #expect(ce.steps.last?.state.articles.itemsLoaded == true)
    }

    @Test(
        "Fixed composed app proves child invariants, child liveness, and cross-feature invariants even under cancel races"
    )
    func provesComposedAppSafeAndLive() {
        let safeApp = Compose<AppState, AppIntent, AppWork>(initialState: AppState()) {
            Scope(state: \.auth, intent: authIntentLens, label: "Auth", AuthFeature())
            Scope(
                state: \.articles, intent: articlesIntentLens, work: articlesWorkLens, label: "Articles",
                ArticlesFeature()
            )

            // Cross-feature coordination: logout clears articles & bumps requestID so even late cancel-raced responses
            // are ignored
            Reduce { state, intent in
                switch intent {
                case .auth(.tapLogout):
                    state.articles.phase = .idle
                    state.articles.itemsLoaded = false
                    state.articles.requestID += 1
                case .articles(.tapRefresh) where !state.auth.isLoggedIn:
                    state.articles.phase = .idle
                case .articles(.fetchSucceeded) where !state.auth.isLoggedIn:
                    state.articles.phase = .idle
                    state.articles.itemsLoaded = false
                default:
                    break
                }
                return []
            }
        }
        .cancelling { work, intent, _ in
            // Cancel in-flight article fetches on auth logout
            if case .articles = work, case .auth(.tapLogout) = intent { return true }
            return false
        }
        .invariant("noArticlesWhenLoggedOut") { state in
            state.auth.isLoggedIn || !state.articles.itemsLoaded
        }

        // Verify lifted child invariants + child liveness + cross-feature invariant even with cancel races enabled!
        #expect(safeApp.invariants.map(\.name).contains("Articles.loadedImpliesRequest"))
        #expect(safeApp.invariants.map(\.name).contains("noArticlesWhenLoggedOut"))
        #expect(safeApp.liveness.map(\.name).contains("Articles.loadingAlwaysSettles"))

        let result = safeApp.verify(options: VerificationOptions(allowCancelRaces: true))
        #expect(result.passed, "\(result.report)")
    }

    @Test("ScopedViewModel projects state slices and forwards intents/cancellations to parent ViewModel")
    @MainActor
    func scopedViewModelRuntime() async {
        let appMachine = Compose<AppState, AppIntent, AppWork>(initialState: AppState()) {
            Scope(state: \.auth, intent: authIntentLens, AuthFeature())
            Scope(state: \.articles, intent: articlesIntentLens, work: articlesWorkLens, ArticlesFeature())
            Reduce { state, intent in
                if case .auth(.tapLogout) = intent {
                    state.articles.phase = .idle
                    state.articles.itemsLoaded = false
                    state.articles.requestID += 1
                }
                return []
            }
        }
        .cancelling { work, intent, _ in
            if case .articles = work, case .auth(.tapLogout) = intent { return true }
            return false
        }

        let appVM = ViewModel(appMachine) { work in
            if case .articles(.fetchArticles(let id)) = work {
                try? await Task.sleep(for: .milliseconds(25))
                return .articles(.fetchSucceeded(id: id))
            }
            return nil
        }

        let authVM = appVM.scope(state: \.auth, intent: AppIntent.auth)
        let articlesVM = appVM.scope(state: \.articles, intent: AppIntent.articles)

        #expect(authVM.isLoggedIn == true)
        #expect(articlesVM.phase == .idle)

        // Dispatch through child scoped ViewModel
        let handle = articlesVM.send(.tapRefresh)
        #expect(articlesVM.phase == .loading)
        #expect(handle.isRunning)

        // Wait for child effect to complete
        await handle.wait()
        #expect(articlesVM.phase == .loaded)
        #expect(articlesVM.itemsLoaded == true)

        // Start another refresh via child VM, then log out via sibling Auth VM -> cancels Articles task & clears state!
        articlesVM.send(.tapRefresh)
        #expect(articlesVM.phase == .loading)

        authVM.send(.tapLogout)
        await appVM.waitForWork()

        #expect(authVM.isLoggedIn == false)
        #expect(articlesVM.phase == .idle)
        #expect(articlesVM.itemsLoaded == false)
    }
}
