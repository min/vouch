import Foundation
import os
import Testing
import Verity
import VerityExamples

// These drive the same view models the SwiftUI and UIKit screens use, with fake services.
// The proofs cover every ordering; these check the wiring to real async work.

/// Suspends callers until opened. Deliberately ignores cancellation, like a network call that has
/// already left the device.
private final class Gate: Sendable {
    private let state = OSAllocatedUnfairLock(initialState: (
        isOpen: false,
        waiters: [CheckedContinuation<Void, Never>]()
    ))

    func wait() async {
        await withCheckedContinuation { continuation in
            let resumeNow = state.withLock { state -> Bool in
                if state.isOpen { return true }
                state.waiters.append(continuation)
                return false
            }
            if resumeNow { continuation.resume() }
        }
    }

    func open() {
        let waiters = state.withLock { state -> [CheckedContinuation<Void, Never>] in
            state.isOpen = true
            defer { state.waiters = [] }
            return state.waiters
        }
        waiters.forEach { $0.resume() }
    }
}

private struct ServiceError: Error {}

@Suite("Search: runtime")
@MainActor
struct SearchRuntimeTests {
    /// Three pages of two items per query.
    private nonisolated static func page(_ query: String, _ page: Int) -> SearchPage {
        let items = (0..<2).map { SearchMachine.Item(id: page * 2 + $0, title: "\(query) #\(page * 2 + $0)") }
        return SearchPage(items: items, hasMore: page < 2)
    }

    private func settle(_ viewModel: ViewModel<SearchMachine>, _ clock: TestClock) async {
        await clock.waitForSleepers()
        await clock.advance(by: SearchMachine.debounceInterval)
        await viewModel.waitForWork()
    }

    @Test("Fast typing sends one request, for the final text")
    func typingIsDebounced() async {
        let clock = TestClock()
        let requests = OSAllocatedUnfairLock(initialState: [String]())
        let viewModel = SearchMachine.makeViewModel(clock: clock) { query, page in
            requests.withLock { $0.append("\(query)/\(page)") }
            return Self.page(query, page)
        }

        viewModel.send(.queryChanged("s"))
        viewModel.send(.queryChanged("sw"))
        viewModel.send(.queryChanged("swift"))
        #expect(viewModel.phase == .debouncing)
        await settle(viewModel, clock)

        #expect(requests.withLock { $0 } == ["swift/0"])
        #expect(viewModel.phase == .loaded)
        #expect(viewModel.items.map(\.title) == ["swift #0", "swift #1"])
    }

    @Test("Scrolling loads each page once and stops at the end")
    func pagination() async {
        let clock = TestClock()
        let requests = OSAllocatedUnfairLock(initialState: [String]())
        let viewModel = SearchMachine.makeViewModel(clock: clock) { query, page in
            requests.withLock { $0.append("\(query)/\(page)") }
            return Self.page(query, page)
        }
        viewModel.send(.queryChanged("swift"))
        await settle(viewModel, clock)

        // Two rapid "reached the end" events while a page is loading: only one request goes out.
        viewModel.send(.reachedEnd)
        viewModel.send(.reachedEnd)
        #expect(viewModel.isLoadingMore)
        await viewModel.waitForWork()
        viewModel.send(.reachedEnd)
        await viewModel.waitForWork()
        viewModel.send(.reachedEnd)
        await viewModel.waitForWork()

        #expect(requests.withLock { $0 } == ["swift/0", "swift/1", "swift/2"])
        #expect(viewModel.items.map(\.id) == Array(0..<6))
        #expect(!viewModel.hasMore)
    }

    @Test("A slow response for an old query never replaces the results of the current one")
    func staleResponseIsDropped() async {
        let clock = TestClock()
        let slow = Gate()
        let viewModel = SearchMachine.makeViewModel(clock: clock) { query, page in
            if query == "old" { await slow.wait() }
            return Self.page(query, page)
        }

        viewModel.send(.queryChanged("old"))
        await clock.waitForSleepers()
        await clock.advance(by: SearchMachine.debounceInterval)
        // "old" is now in flight and stuck. The user keeps typing.
        viewModel.send(.queryChanged("new"))
        await settle(viewModel, clock)
        #expect(viewModel.items.map(\.title) == ["new #0", "new #1"])

        slow.open()
        try? await Task.sleep(for: .milliseconds(50))
        #expect(viewModel.resultsQuery == "new")
        #expect(viewModel.items.map(\.title) == ["new #0", "new #1"])
    }

    @Test("A failed refresh keeps the results already on screen")
    func failedRefreshKeepsResults() async {
        let clock = TestClock()
        let failing = OSAllocatedUnfairLock(initialState: false)
        let viewModel = SearchMachine.makeViewModel(clock: clock) { query, page in
            if failing.withLock({ $0 }) { throw ServiceError() }
            return Self.page(query, page)
        }
        viewModel.send(.queryChanged("swift"))
        await settle(viewModel, clock)

        failing.withLock { $0 = true }
        await viewModel.send(.refresh).wait()

        #expect(viewModel.phase == .loaded)
        #expect(!viewModel.isRefreshing)
        #expect(viewModel.items.count == 2)
    }
}

@Suite("Checkout: runtime")
@MainActor
struct CheckoutRuntimeTests {
    @Test("A challenged payment is captured once the user confirms")
    func challengeThenCapture() async {
        let captured = OSAllocatedUnfairLock(initialState: [Int]())
        let viewModel = CheckoutMachine.makeViewModel(payments: PaymentService(
            authorize: { _ in .needsChallenge },
            capture: { attempt in captured.withLock { $0.append(attempt) } }
        ))

        await viewModel.send(.tapPay).wait()
        #expect(viewModel.step == .challenge)

        // A second tap while the challenge is up does nothing.
        viewModel.send(.tapPay)
        #expect(viewModel.attempt == 1)

        viewModel.send(.challengePassed)
        await viewModel.waitForWork()
        #expect(viewModel.step == .paid)
        #expect(captured.withLock { $0 } == [1])
    }

    @Test("Cancel, pay again: the abandoned attempt's late authorization charges nothing")
    func cancelledAttemptIsNeverCharged() async {
        let firstAttempt = Gate()
        let captured = OSAllocatedUnfairLock(initialState: [Int]())
        let viewModel = CheckoutMachine.makeViewModel(payments: PaymentService(
            authorize: { attempt in
                if attempt == 1 { await firstAttempt.wait() }
                return .authorized
            },
            capture: { attempt in captured.withLock { $0.append(attempt) } }
        ))

        viewModel.send(.tapPay)
        #expect(viewModel.step == .authorizing)
        viewModel.cancel(.tapPay)
        #expect(viewModel.step == .cart)

        viewModel.send(.tapPay)
        await viewModel.waitForWork()
        #expect(viewModel.step == .paid)

        // The bank finally answers the first, cancelled attempt.
        firstAttempt.open()
        try? await Task.sleep(for: .milliseconds(50))

        #expect(captured.withLock { $0 } == [2])
        #expect(viewModel.chargedAttempt == 2)
        #expect(viewModel.captures == 1)
    }

    @Test("A failed capture is retried for the same attempt")
    func captureRetry() async {
        let captureCalls = OSAllocatedUnfairLock(initialState: [Int]())
        let viewModel = CheckoutMachine.makeViewModel(payments: PaymentService(
            authorize: { _ in .authorized },
            capture: { attempt in
                let isFirstCall = captureCalls.withLock { calls -> Bool in
                    calls.append(attempt)
                    return calls.count == 1
                }
                if isFirstCall { throw ServiceError() }
            }
        ))

        viewModel.send(.tapPay)
        await viewModel.waitForWork()
        #expect(viewModel.step == .captureFailed)

        viewModel.send(.retryCapture)
        await viewModel.waitForWork()
        #expect(viewModel.step == .paid)
        #expect(captureCalls.withLock { $0 } == [1, 1])
    }

    @Test("A network failure returns to the cart with an error, and paying again works")
    func networkFailure() async {
        let online = OSAllocatedUnfairLock(initialState: false)
        let viewModel = CheckoutMachine.makeViewModel(payments: PaymentService(
            authorize: { _ in
                if !online.withLock({ $0 }) { throw ServiceError() }
                return .authorized
            },
            capture: { _ in }
        ))

        viewModel.send(.tapPay)
        await viewModel.waitForWork()
        #expect(viewModel.step == .cart)
        #expect(viewModel.error == .network)

        online.withLock { $0 = true }
        viewModel.send(.tapPay)
        await viewModel.waitForWork()
        #expect(viewModel.step == .paid)
        #expect(viewModel.error == nil)
    }
}
