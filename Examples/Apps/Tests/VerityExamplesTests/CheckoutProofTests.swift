import Testing
import Verity
import VerityExamples
import VerityTesting

@Suite("Checkout: proofs")
struct CheckoutProofTests {
    /// Two pay attempts, with every authorization outcome, the challenge passed or abandoned, a capture
    /// retry, and (explored automatically, because the machine declares a `cancellationIntent`) the
    /// user cancelling while authorizing.
    private func session() -> ProofGroup<CheckoutMachine> {
        ProofGroup {
            allow(.tapPay).upTo(2)
            allow(.challengePassed).upTo(1)
            allow(.challengeAbandoned).upTo(1)
            allow(.retryCapture).upTo(1)
            // The response to a cancelled authorization may already be on its way.
            simulateCancelRaces()

            always("the charged attempt is the one on screen") { state in
                switch state.step {
                case .capturing, .paid, .captureFailed: state.chargedAttempt == state.attempt
                case .cart, .authorizing, .challenge: true
                }
            }
            always("at most one capture") { $0.captures <= 1 }
            always("paid means exactly one capture") { ($0.step == .paid) == ($0.captures == 1) }
            always("an error is only shown on the cart") { $0.error == nil || $0.step == .cart }

            eventuallyFinishes("authorization ends") { $0.step == .authorizing }
            eventuallyFinishes("capture ends") { $0.step == .capturing }
        }
    }

    @Test("No ordering of taps, cancels, challenges and late responses charges the wrong attempt or twice")
    func checkoutIsCorrect() {
        let result = CheckoutMachine().verify {
            session()
            mustReach("paid") { $0.step == .paid }
            mustReach("paid on the second attempt") { $0.step == .paid && $0.attempt == 2 }
            mustReach("a challenge") { $0.step == .challenge }
            mustReach("a declined card") { $0.error == .declined }
            mustReach("a failed capture") { $0.step == .captureFailed }
            requireFullCoverage()
        }
        #expect(result.passed, "\(result.report)\n\(result.coverageReport)")
        #expect(result.isExhaustive)
    }

    @Test("Without the attempt check, the proof finds the cancelled attempt that gets charged")
    func cancelledAttemptBugIsFound() throws {
        let result = CheckoutMachine(checksAttempt: false).verify {
            session()
        }
        #expect(!result.passed)
        let counterexample = try #require(result.counterexample)
        #expect(counterexample.propertyName == "the charged attempt is the one on screen")

        // Pay, cancel, pay again, and the first attempt's authorization arrives late.
        let events = counterexample.steps.map { "\($0.event)" }
        #expect(events.contains { $0.contains("payCancelled") })
        let last = try #require(counterexample.steps.last)
        #expect(last.state.attempt == 2)
        #expect(last.state.chargedAttempt == 1)
    }
}
