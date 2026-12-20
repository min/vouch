#if canImport(SwiftUI)
    import SwiftUI
    import Verity

    /// SwiftUI front end for ``CheckoutMachine``.
    public struct CheckoutView: View {
        private let viewModel: ViewModel<CheckoutMachine>
        private let total: String

        public init(viewModel: ViewModel<CheckoutMachine>, total: String) {
            self.viewModel = viewModel
            self.total = total
        }

        public var body: some View {
            VStack(spacing: 16) {
                Text("Total \(total)").font(.title2)

                if let error = viewModel.error {
                    Text(error == .declined ? "Your card was declined." : "We couldn't reach the bank.")
                        .foregroundStyle(.red)
                }

                switch viewModel.step {
                case .cart, .challenge:
                    Button("Pay \(total)") { viewModel.send(.tapPay) }
                        .buttonStyle(.borderedProminent)
                        .disabled(!viewModel.canPay)
                case .authorizing:
                    ProgressView("Contacting your bank…")
                    // Cancels the authorization request; the machine returns to the cart.
                    Button("Cancel") { viewModel.cancel(.tapPay) }
                case .capturing:
                    // No cancel button: money is moving.
                    ProgressView("Finishing payment…")
                case .paid:
                    Label("Paid", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                case .captureFailed:
                    Text("The payment didn't go through.")
                    Button("Try again") { viewModel.send(.retryCapture) }
                }
            }
            .padding()
            .sheet(isPresented: isChallengePresented) {
                VStack(spacing: 16) {
                    Text("Confirm this payment with your bank").font(.headline)
                    Button("Confirm") { viewModel.send(.challengePassed) }
                        .buttonStyle(.borderedProminent)
                }
                .padding()
                .presentationDetents([.medium])
            }
        }

        /// The sheet is presented exactly while the machine is in `.challenge`. Swiping it away is the
        /// user abandoning the challenge.
        private var isChallengePresented: Binding<Bool> {
            Binding(
                get: { viewModel.step == .challenge },
                set: { isPresented in
                    if !isPresented { viewModel.send(.challengeAbandoned) }
                }
            )
        }
    }
#endif
