#if os(iOS)
    import UIKit
    import Verity

    /// UIKit front end for ``CheckoutMachine``, driven by the same view model as ``CheckoutView``.
    public final class CheckoutViewController: UIViewController {
        private let viewModel: ViewModel<CheckoutMachine>
        private let total: String

        private let messageLabel = UILabel()
        private let spinner = UIActivityIndicatorView(style: .medium)
        private let primaryButton = UIButton(configuration: .borderedProminent())
        private let cancelButton = UIButton(configuration: .plain())
        private weak var challengeAlert: UIAlertController?

        public init(viewModel: ViewModel<CheckoutMachine>, total: String) {
            self.viewModel = viewModel
            self.total = total
            super.init(nibName: nil, bundle: nil)
        }

        @available(*, unavailable)
        public required init?(coder _: NSCoder) {
            nil
        }

        override public func viewDidLoad() {
            super.viewDidLoad()
            view.backgroundColor = .systemBackground
            messageLabel.numberOfLines = 0
            messageLabel.textAlignment = .center
            cancelButton.setTitle("Cancel", for: .normal)

            primaryButton.addAction(UIAction { [weak self] _ in self?.primaryTapped() }, for: .touchUpInside)
            // Cancels the authorization request; the machine returns to the cart.
            cancelButton.addAction(UIAction { [weak self] _ in self?.viewModel.cancel(.tapPay) }, for: .touchUpInside)

            let stack = UIStackView(arrangedSubviews: [messageLabel, spinner, primaryButton, cancelButton])
            stack.axis = .vertical
            stack.spacing = 16
            stack.alignment = .center
            stack.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(stack)
            NSLayoutConstraint.activate([
                stack.centerYAnchor.constraint(equalTo: view.centerYAnchor),
                stack.leadingAnchor.constraint(equalTo: view.layoutMarginsGuide.leadingAnchor),
                stack.trailingAnchor.constraint(equalTo: view.layoutMarginsGuide.trailingAnchor),
            ])

            observeState { [weak self] in self?.render() }
            // Reads only `step`, so it re-runs only when the step changes.
            observeState { [weak self] in self?.syncChallenge() }
        }

        private func render() {
            let step = viewModel.step
            switch step {
            case .cart, .challenge:
                messageLabel.text = switch viewModel.error {
                case .declined: "Your card was declined."
                case .network: "We couldn't reach the bank."
                case nil: "Total \(total)"
                }
            case .authorizing: messageLabel.text = "Contacting your bank…"
            case .capturing: messageLabel.text = "Finishing payment…"
            case .paid: messageLabel.text = "Paid"
            case .captureFailed: messageLabel.text = "The payment didn't go through."
            }

            if viewModel.isBusy { spinner.startAnimating() } else { spinner.stopAnimating() }
            cancelButton.isHidden = step != .authorizing
            primaryButton.isHidden = viewModel.isBusy || step == .paid
            primaryButton.isEnabled = viewModel.canPay || step == .captureFailed
            primaryButton.setTitle(step == .captureFailed ? "Try again" : "Pay \(total)", for: .normal)
        }

        /// Presents the bank challenge exactly while the machine is in `.challenge`.
        private func syncChallenge() {
            if viewModel.step == .challenge {
                guard challengeAlert == nil else { return }
                let alert = UIAlertController(
                    title: "Confirm this payment with your bank",
                    message: nil,
                    preferredStyle: .alert
                )
                alert.addAction(UIAlertAction(title: "Not now", style: .cancel) { [weak self] _ in
                    self?.viewModel.send(.challengeAbandoned)
                })
                alert.addAction(UIAlertAction(title: "Confirm", style: .default) { [weak self] _ in
                    self?.viewModel.send(.challengePassed)
                })
                challengeAlert = alert
                present(alert, animated: true)
            } else {
                challengeAlert?.dismiss(animated: true)
            }
        }

        private func primaryTapped() {
            viewModel.send(viewModel.step == .captureFailed ? .retryCapture : .tapPay)
        }
    }
#endif
