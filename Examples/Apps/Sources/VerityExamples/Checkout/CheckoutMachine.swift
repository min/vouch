import Foundation
import Verity

/// Paying for an order: authorize, optionally pass a bank challenge, then capture.
///
/// The property that matters is about money: the charge that goes through must be for the attempt the
/// user is looking at, and there is never more than one. The user can cancel while authorizing and try
/// again, so a response for an abandoned attempt can arrive in the middle of a later one.
public struct CheckoutMachine: StateMachine {
    public enum Step: Hashable, Sendable {
        case cart
        case authorizing
        /// The bank wants the user to confirm (3-D Secure style); shown as a sheet.
        case challenge
        case capturing
        case paid
        case captureFailed
    }

    public enum PaymentError: Hashable, Sendable {
        case declined
        case network
    }

    public struct State: Hashable, Sendable {
        public var step = Step.cart
        /// Counts pay attempts; identifies which one a response belongs to.
        public var attempt = 0
        /// The attempt whose money is being, or has been, captured.
        public var chargedAttempt: Int?
        public var captures = 0
        /// Shown on the cart after a failed authorization.
        public var error: PaymentError?

        public init() {}

        public var canPay: Bool {
            step == .cart
        }

        public var isBusy: Bool {
            step == .authorizing || step == .capturing
        }
    }

    public enum Intent: Hashable, Sendable {
        case tapPay
        /// Delivered when the user cancels while authorizing (`viewModel.cancel(.tapPay)`).
        case payCancelled
        case authorized(attempt: Int)
        case needsChallenge(attempt: Int)
        case authorizationFailed(attempt: Int, PaymentError)
        case challengePassed
        case challengeAbandoned
        case captured(attempt: Int)
        case captureFailed(attempt: Int)
        case retryCapture
    }

    public enum Operation: Hashable, Sendable {
        case authorize(attempt: Int)
        case capture(attempt: Int)
    }

    public typealias Work = AsyncWork<Operation, Intent>

    public let initialState = State()

    /// `false` reproduces the bug of trusting any authorization that arrives while authorizing, without
    /// checking which attempt it belongs to.
    private let checksAttempt: Bool

    public init(checksAttempt: Bool = true) {
        self.checksAttempt = checksAttempt
    }

    public func reduce(_ state: inout State, intent: Intent) -> [Work] {
        switch intent {
        case .tapPay:
            // Ignoring taps outside `.cart` is what makes a double tap harmless.
            guard state.step == .cart else { return [] }
            state.attempt += 1
            state.step = .authorizing
            state.error = nil
            let attempt = state.attempt
            return [
                .branching(
                    .authorize(attempt: attempt),
                    outcomes: [
                        .authorized(attempt: attempt),
                        .needsChallenge(attempt: attempt),
                        .authorizationFailed(attempt: attempt, .declined),
                        .authorizationFailed(attempt: attempt, .network),
                    ]
                ),
            ]

        case .payCancelled:
            guard state.step == .authorizing else { return [] }
            state.step = .cart
            return []

        case .authorized(let attempt):
            guard state.step == .authorizing, isCurrent(attempt, in: state) else { return [] }
            return startCapture(of: attempt, &state)

        case .needsChallenge(let attempt):
            guard state.step == .authorizing, isCurrent(attempt, in: state) else { return [] }
            state.step = .challenge
            return []

        case .authorizationFailed(let attempt, let error):
            guard state.step == .authorizing, isCurrent(attempt, in: state) else { return [] }
            state.step = .cart
            state.error = error
            return []

        case .challengePassed:
            guard state.step == .challenge else { return [] }
            return startCapture(of: state.attempt, &state)

        case .challengeAbandoned:
            guard state.step == .challenge else { return [] }
            state.step = .cart
            return []

        case .captured(let attempt):
            guard state.step == .capturing, attempt == state.chargedAttempt else { return [] }
            state.captures += 1
            state.step = .paid
            return []

        case .captureFailed(let attempt):
            guard state.step == .capturing, attempt == state.chargedAttempt else { return [] }
            state.step = .captureFailed
            return []

        case .retryCapture:
            // Retries the same attempt, so the payment provider can deduplicate it.
            guard state.step == .captureFailed, let attempt = state.chargedAttempt else { return [] }
            return startCapture(of: attempt, &state)
        }
    }

    /// Cancelling the pay tap returns to the cart. Capture is deliberately not cancellable: its work is
    /// started by `.authorized` / `.challengePassed`, so `cancel(.tapPay)` cannot reach it.
    public func cancellationIntent(for intent: Intent) -> Intent? {
        intent == .tapPay ? .payCancelled : nil
    }

    private func isCurrent(_ attempt: Int, in state: State) -> Bool {
        !checksAttempt || attempt == state.attempt
    }

    private func startCapture(of attempt: Int, _ state: inout State) -> [Work] {
        state.step = .capturing
        state.chargedAttempt = attempt
        return [
            .throwing(
                .capture(attempt: attempt),
                onSuccess: .captured(attempt: attempt),
                onFailure: .captureFailed(attempt: attempt)
            ),
        ]
    }
}

// MARK: - Runtime

public struct PaymentService: Sendable {
    public enum Authorization: Sendable {
        case authorized
        case needsChallenge
        case declined
    }

    /// Throws for transport failures.
    public var authorize: @Sendable (_ attempt: Int) async throws -> Authorization
    public var capture: @Sendable (_ attempt: Int) async throws -> Void

    public init(
        authorize: @escaping @Sendable (_ attempt: Int) async throws -> Authorization,
        capture: @escaping @Sendable (_ attempt: Int) async throws -> Void
    ) {
        self.authorize = authorize
        self.capture = capture
    }
}

@MainActor
public extension CheckoutMachine {
    /// The view model both the SwiftUI and the UIKit screens use.
    static func makeViewModel(payments: PaymentService) -> ViewModel<CheckoutMachine> {
        ViewModel(CheckoutMachine(), execute: { operation in
            switch operation {
            case .authorize(let attempt):
                do {
                    switch try await payments.authorize(attempt) {
                    case .authorized: return .authorized(attempt: attempt)
                    case .needsChallenge: return .needsChallenge(attempt: attempt)
                    case .declined: return .authorizationFailed(attempt: attempt, .declined)
                    }
                } catch is CancellationError {
                    return nil
                } catch {
                    return .authorizationFailed(attempt: attempt, .network)
                }
            case .capture(let attempt):
                do {
                    try await payments.capture(attempt)
                    return .captured(attempt: attempt)
                } catch {
                    return .captureFailed(attempt: attempt)
                }
            }
        })
    }
}
