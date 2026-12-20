import SwiftUI
import VerityExamples

/// Hosts the four example screens with in-memory services, so they can be run and UI-tested.
@main
struct DemoApp: App {
    var body: some Scene {
        WindowGroup {
            NavigationStack {
                List {
                    Section("Search") {
                        NavigationLink("Search (SwiftUI)") {
                            SearchView(viewModel: SearchMachine.makeViewModel(search: DemoServices.search))
                                .toolbar(.hidden, for: .navigationBar)
                        }
                        NavigationLink("Search (UIKit)") {
                            HostedController {
                                UINavigationController(
                                    rootViewController: SearchViewController(
                                        viewModel: SearchMachine.makeViewModel(search: DemoServices.search)
                                    )
                                )
                            }
                            .ignoresSafeArea()
                            .toolbar(.hidden, for: .navigationBar)
                        }
                    }
                    Section("Checkout") {
                        NavigationLink("Checkout (SwiftUI)") {
                            CheckoutView(
                                viewModel: CheckoutMachine.makeViewModel(payments: DemoServices.payments()),
                                total: "$42.00"
                            )
                        }
                        NavigationLink("Checkout (UIKit)") {
                            HostedController {
                                CheckoutViewController(
                                    viewModel: CheckoutMachine.makeViewModel(payments: DemoServices.payments()),
                                    total: "$42.00"
                                )
                            }
                        }
                    }
                }
                .navigationTitle("Verity examples")
            }
        }
    }
}

/// Shows a UIKit view controller inside SwiftUI navigation.
private struct HostedController<Controller: UIViewController>: UIViewControllerRepresentable {
    let make: @MainActor () -> Controller

    func makeUIViewController(context _: Context) -> Controller {
        make()
    }

    func updateUIViewController(_: Controller, context _: Context) {}
}
