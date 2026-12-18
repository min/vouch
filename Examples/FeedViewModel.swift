import Foundation
import Verity

/// Example MVI `StateMachine` that drives a SwiftUI `ViewModel<FeedMachine>` at runtime
/// and is exhaustively verified via `FeedMachine().verify()` in `swift test`.
public struct FeedMachine: StateMachine {
    public enum Phase: String, Hashable, Sendable {
        case idle, loading, loaded, failed
    }

    public struct State: Hashable, Sendable {
        public var phase: Phase = .idle
        public var isLoggedIn: Bool = true
        public var activeRequestID: Int = 0
        public var displayedVersion: Int = 0
        public var errorMessage: String?

        public init() {}
    }

    public enum Intent: Hashable, Sendable {
        case tapRefresh
        case tapLogout
        case fetchSucceeded(requestID: Int)
        case fetchFailed(requestID: Int)
    }

    public enum Work: Hashable, Sendable {
        case fetchFeed(requestID: Int)
    }

    public let initialState = State()

    public init() {}

    public func reduce(_ state: inout State, intent: Intent) -> [Work] {
        switch intent {
        case .tapRefresh:
            guard state.isLoggedIn else { return [] }
            state.activeRequestID += 1
            state.phase = .loading
            state.errorMessage = nil
            return [.fetchFeed(requestID: state.activeRequestID)]

        case .tapLogout:
            state.isLoggedIn = false
            state.phase = .idle
            state.displayedVersion = 0
            state.errorMessage = nil
            return []

        case .fetchSucceeded(let id):
            // Guard against both logout-mid-fetch and stale out-of-order responses!
            guard state.isLoggedIn, id == state.activeRequestID else { return [] }
            state.phase = .loaded
            state.displayedVersion = id
            state.errorMessage = nil
            return []

        case .fetchFailed(let id):
            guard state.isLoggedIn, id == state.activeRequestID else { return [] }
            state.phase = .failed
            state.errorMessage = "Request \(id) failed"
            return []
        }
    }

    public func shouldCancel(_ work: Work, on intent: Intent, state: State) -> Bool {
        if case .tapLogout = intent { return true }
        if case .fetchFeed(let id) = work, case .tapRefresh = intent {
            return id < state.activeRequestID
        }
        return false
    }

    // MARK: Verification Model

    public func userIntents(in state: State) -> [Intent] {
        var intents: [Intent] = []
        if state.isLoggedIn, state.activeRequestID < 2 {
            intents.append(.tapRefresh)
        }
        if state.isLoggedIn {
            intents.append(.tapLogout)
        }
        return intents
    }

    public func outcomes(of work: Work) -> [Intent] {
        switch work {
        case .fetchFeed(let id):
            [.fetchSucceeded(requestID: id), .fetchFailed(requestID: id)]
        }
    }

    public var invariants: [Invariant<State>] {
        [
            Invariant("noDataWhenLoggedOut") { $0.isLoggedIn || $0.displayedVersion == 0 },
            Invariant("noErrorWhileLoading") { $0.phase != .loading || $0.errorMessage == nil },
            Invariant("noStaleVersionDisplayed") { $0.displayedVersion <= $0.activeRequestID },
        ]
    }

    public var liveness: [Liveness<State>] {
        [
            .leadsTo(
                "loadingAlwaysSettles",
                from: { $0.phase == .loading },
                to: { $0.phase != .loading }
            ),
        ]
    }
}

/*
 // SwiftUI usage:
 struct FeedView: View {
     @State private var viewModel = ViewModel(FeedMachine()) { work in
         switch work {
         case .fetchFeed(let id):
             do {
                 try await api.fetchFeed()
                 return .fetchSucceeded(requestID: id)
             } catch {
                 return .fetchFailed(requestID: id)
             }
         }
     }

     var body: some View {
         VStack {
             Text("Phase: \(viewModel.phase.rawValue)")
             Button("Refresh") { viewModel.send(.tapRefresh) }
             Button("Logout")  { viewModel.send(.tapLogout) }
         }
     }
 }
 */
