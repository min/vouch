import Testing
import Verity
import VerityExamples
import VerityTesting

@Suite("Search: proofs")
struct SearchProofTests {
    /// What a user can do, and how often, in one explored session: type (two different queries and
    /// clearing the field), scroll to the end, pull to refresh, and retry after a failure.
    private func userActions() -> ProofGroup<SearchMachine> {
        ProofGroup {
            allow(anyOf: [.queryChanged("a"), .queryChanged("b"), .queryChanged("")]).upTo(3)
            allow(.reachedEnd).upTo(2)
            allow(.refresh).upTo(1)
            allow(.retry).upTo(1)
        }
    }

    private func properties() -> ProofGroup<SearchMachine> {
        ProofGroup {
            always("results on screen answer the query on screen") { state in
                guard state.phase == .loaded || state.phase == .empty else { return true }
                return state.resultsQuery == state.query
            }
            never("loading more while refreshing") { $0.isLoadingMore && $0.isRefreshing }
            whenever(\.isLoadingMore).mustHold("load more only on a loaded list with more pages") { state in
                state.phase == .loaded && state.hasMore
            }
            whenever(\.isRefreshing).mustHold("refresh only with results on screen") { state in
                state.phase == .loaded || state.phase == .empty
            }
            always("an empty query shows nothing") { state in
                !state.query.isEmpty || (state.phase == .idle && state.items.isEmpty)
            }

            eventuallyFinishes("the debounce ends") { $0.phase == .debouncing }
            eventuallyFinishes("a search ends") { $0.phase == .searching }
            eventuallyFinishes("load more ends", \.isLoadingMore)
            eventuallyFinishes("a refresh ends", \.isRefreshing)
        }
    }

    @Test("Every ordering of typing, paging, refreshing and late responses keeps the screen consistent")
    func searchIsCorrect() {
        let result = SearchMachine().verify {
            userActions()
            properties()
            // A cancelled request's response may already be on its way when the cancel lands.
            simulateCancelRaces()

            mustReach("a second page") { $0.nextPage == 2 }
            mustReach("the end of the results") { $0.phase == .loaded && !$0.hasMore }
            mustReach("no results") { $0.phase == .empty }
            mustReach("a failed search") { $0.phase == .failed }
            mustReach("a failed load more", \.loadMoreFailed)
            requireFullCoverage()
        }
        #expect(result.passed, "\(result.report)\n\(result.coverageReport)")
        #expect(result.truncatingBounds.isEmpty)
    }

    @Test("Without the stale-response check, the proof finds the interleaving that shows the wrong results")
    func staleResponseBugIsFound() throws {
        let result = SearchMachine(rejectsStaleResponses: false).verify {
            userActions()
            properties()
            simulateCancelRaces()
        }
        #expect(!result.passed)
        let counterexample = try #require(result.counterexample)
        #expect(counterexample.propertyName == "results on screen answer the query on screen")
        // The shortest way to hit it: search one query, type another, and let the first response
        // arrive after the second search has started.
        let last = try #require(counterexample.steps.last)
        #expect(last.state.resultsQuery != last.state.query)
    }

    @Test("The same bug is invisible if late responses are not considered")
    func bugNeedsCancelRacesToSurface() {
        let result = SearchMachine(rejectsStaleResponses: false).verify {
            userActions()
            properties()
        }
        // Cancellation is cooperative: with a perfectly prompt cancel the bug never shows, which is
        // why it survives ordinary testing.
        #expect(result.passed, "\(result.report)")
    }
}
