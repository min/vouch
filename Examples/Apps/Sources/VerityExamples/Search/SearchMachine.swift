import Foundation
import Verity

/// Search-as-you-type with pagination and pull-to-refresh.
///
/// The hard part of this screen is ordering, not layout: a keystroke can land while a request is in
/// flight, a slow response for an old query can arrive after a newer one started, and "load more" can
/// overlap a refresh. The proofs in `SearchProofTests` check every such ordering.
public struct SearchMachine: StateMachine {
    public struct Item: Equatable, Sendable, Identifiable {
        public let id: Int
        public let title: String

        public init(id: Int, title: String) {
            self.id = id
            self.title = title
        }
    }

    public enum Phase: Hashable, Sendable {
        /// Empty query, nothing shown.
        case idle
        /// The user is typing; waiting for them to pause.
        case debouncing
        /// First page of a new query is loading.
        case searching
        case loaded
        /// The query returned no results.
        case empty
        case failed
    }

    /// What kind of page the server returned. The reducer branches on this, so it is part of the
    /// intent itself and never derived from the `@ProofIgnored` item payload.
    public enum PageKind: Hashable, Sendable, CaseIterable {
        /// Has items, and more pages follow.
        case full
        /// Has items, and is the final page.
        case last
        /// No items at all.
        case empty
    }

    public struct State: Equatable, Sendable {
        /// The text in the search field.
        public var query = ""
        public var phase = Phase.idle
        public var items: [Item] = []
        /// The query `items` were fetched for.
        public var resultsQuery: String?
        /// The next page to request.
        public var nextPage = 0
        public var hasMore = false
        public var isLoadingMore = false
        public var isRefreshing = false
        public var loadMoreFailed = false

        public init() {}
    }

    /// Everything the reducer branches on. `items` is display data, so proofs leave it out and the
    /// state space stays small no matter how many results a query returns.
    public struct ProofKey: Hashable, Sendable {
        let query: String
        let phase: Phase
        let resultsQuery: String?
        let nextPage: Int
        let hasMore: Bool
        let isLoadingMore: Bool
        let isRefreshing: Bool
        let loadMoreFailed: Bool
    }

    public enum Intent: Hashable, Sendable {
        case queryChanged(String)
        case debounceElapsed(String)
        case retry
        case refresh
        /// The list scrolled to its last row.
        case reachedEnd
        case pageLoaded(query: String, page: Int, kind: PageKind, items: ProofIgnored<[Item]> = [])
        case pageFailed(query: String, page: Int)
    }

    public enum Operation: Hashable, Sendable {
        case debounce(String)
        case fetch(query: String, page: Int)
    }

    public typealias Work = AsyncWork<Operation, Intent>

    public static let debounceInterval: Duration = .milliseconds(300)

    public let initialState = State()

    /// `false` reproduces a classic bug: accepting whatever response arrives, without checking that it
    /// answers the query currently on screen. The proofs show the exact interleaving that breaks it.
    private let rejectsStaleResponses: Bool

    public init(rejectsStaleResponses: Bool = true) {
        self.rejectsStaleResponses = rejectsStaleResponses
    }

    public func proofKey(for state: State) -> ProofKey {
        ProofKey(
            query: state.query,
            phase: state.phase,
            resultsQuery: state.resultsQuery,
            nextPage: state.nextPage,
            hasMore: state.hasMore,
            isLoadingMore: state.isLoadingMore,
            isRefreshing: state.isRefreshing,
            loadMoreFailed: state.loadMoreFailed
        )
    }

    public func reduce(_ state: inout State, intent: Intent) -> [Work] {
        switch intent {
        case .queryChanged(let query):
            guard query != state.query else { return [] }
            state = State()
            state.query = query
            guard !query.isEmpty else { return [] }
            state.phase = .debouncing
            return [
                .debounced(
                    .debounce(query),
                    for: Self.debounceInterval,
                    onComplete: .debounceElapsed(query),
                    cancelGroup: "debounce"
                ),
            ]

        case .debounceElapsed(let query):
            guard state.phase == .debouncing, query == state.query else { return [] }
            state.phase = .searching
            return [fetch(query, page: 0)]

        case .retry:
            guard state.phase == .failed else { return [] }
            state.phase = .searching
            return [fetch(state.query, page: 0)]

        case .refresh:
            guard state.phase == .loaded || state.phase == .empty, !state.isRefreshing else { return [] }
            state.isRefreshing = true
            // The refresh request supersedes a pending "load more" (same cancel group).
            state.isLoadingMore = false
            return [fetch(state.query, page: 0)]

        case .reachedEnd:
            guard state.phase == .loaded, state.hasMore, !state.isLoadingMore, !state.isRefreshing else { return [] }
            state.isLoadingMore = true
            state.loadMoreFailed = false
            return [fetch(state.query, page: state.nextPage)]

        case .pageLoaded(let query, let page, let kind, let items):
            if rejectsStaleResponses, query != state.query { return [] }
            if page == 0 {
                guard state.phase == .searching || state.isRefreshing else { return [] }
                state.items = items.wrappedValue
                state.resultsQuery = query
                state.nextPage = 1
                state.hasMore = kind == .full
                state.phase = kind == .empty ? .empty : .loaded
                state.isRefreshing = false
                state.loadMoreFailed = false
            } else {
                guard state.isLoadingMore, page == state.nextPage else { return [] }
                state.items += items.wrappedValue
                state.nextPage += 1
                state.hasMore = kind == .full
                state.isLoadingMore = false
            }
            return []

        case .pageFailed(let query, let page):
            if rejectsStaleResponses, query != state.query { return [] }
            if page == 0 {
                if state.isRefreshing {
                    // Keep showing the results we already have.
                    state.isRefreshing = false
                } else if state.phase == .searching {
                    state.phase = .failed
                }
            } else if state.isLoadingMore, page == state.nextPage {
                state.isLoadingMore = false
                state.loadMoreFailed = true
            }
            return []
        }
    }

    /// A request for a query that is no longer on screen is cancelled.
    ///
    /// The first version of this rule cancelled on every `.queryChanged`. The proof rejected it:
    /// re-submitting the same text left the reducer's state untouched but cancelled the request, and
    /// the screen stayed in `.searching` forever.
    public func shouldCancel(_ work: Work, on _: Intent, state: State) -> Bool {
        guard case .fetch(let query, _) = work.operation else { return false }
        return query != state.query
    }

    /// One request at a time: a new fetch cancels the previous one.
    private func fetch(_ query: String, page: Int) -> Work {
        let kinds: [PageKind] = page == 0 ? PageKind.allCases : [.full, .last]
        return .branching(
            .fetch(query: query, page: page),
            outcomes: kinds.map { .pageLoaded(query: query, page: page, kind: $0) }
                + [.pageFailed(query: query, page: page)],
            cancelGroup: "fetch",
            cancelsPrevious: true
        )
    }
}

// MARK: - Runtime

public struct SearchPage: Sendable {
    public var items: [SearchMachine.Item]
    public var hasMore: Bool

    public init(items: [SearchMachine.Item], hasMore: Bool) {
        self.items = items
        self.hasMore = hasMore
    }
}

public typealias SearchService = @Sendable (_ query: String, _ page: Int) async throws -> SearchPage

@MainActor
public extension SearchMachine {
    /// The view model both the SwiftUI and the UIKit screens use.
    static func makeViewModel(
        clock: (any VerityClock)? = nil,
        search: @escaping SearchService
    ) -> ViewModel<SearchMachine> {
        ViewModel(SearchMachine(), clock: clock, execute: { operation in
            switch operation {
            case .debounce(let query):
                return .debounceElapsed(query)
            case .fetch(let query, let page):
                do {
                    let result = try await search(query, page)
                    let kind: PageKind = result.items.isEmpty && page == 0 ? .empty : (result.hasMore ? .full : .last)
                    return .pageLoaded(query: query, page: page, kind: kind, items: ProofIgnored(result.items))
                } catch {
                    return .pageFailed(query: query, page: page)
                }
            }
        })
    }
}
