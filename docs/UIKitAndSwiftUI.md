# SwiftUI & UIKit Integration

`ViewModel<M>` and `ScopedViewModel<State, Intent>` are `@MainActor`, `@dynamicMemberLookup`, and Swift 6 strict-concurrency compliant.

## SwiftUI (iOS 17+ / macOS 14+)

`ViewModel` conforms to `@Observable`, so reading properties inside `body` automatically tracks fine-grained dependencies:

```swift
struct DashboardView: View {
    @State private var vm = ViewModel(DashboardMachine()) { op in
        switch op {
        case .fetchDashboard: try await api.fetchDashboard()
        case .filterItems(let f, _): await filterEngine.run(f)
        }
    }

    var body: some View {
        VStack {
            Picker("Filter", selection: vm.binding(\.filter, send: DashboardMachine.Intent.selectFilter)) {
                Text("All").tag(DashboardMachine.Filter.all)
                Text("Active").tag(DashboardMachine.Filter.active)
            }
            Button("Refresh") { vm.send(.refresh) }
        }
        .task {
            let handle = vm.send(.refresh)
            await handle.wait()
        }
    }
}
```

## UIKit (`UIViewController` & `UIView`)

Use `observe(_:)` for deduplicated `@MainActor` slice updates, `ObservationToken.store(in:)` for automatic cleanup on `deinit`, and `IntentHandle.cancel()` for view lifecycle cancellation:

```swift
final class DashboardViewController: UIViewController {
    private let viewModel: ViewModel<DashboardMachine>
    private var observations: Set<ObservationToken> = []
    private var refreshHandle: IntentHandle?

    override func viewDidLoad() {
        super.viewDidLoad()

        // Fires immediately and only re-fires when `phase` actually changes
        viewModel.observe(\.phase) { [weak self] phase in
            self?.render(phase)
        }.store(in: &observations)

        // Pass a focused slice to a reusable UIView
        let filterView = FilterBarView(
            viewModel: viewModel.scope(state: \.filter, intent: DashboardMachine.Intent.selectFilter)
        )
        view.addSubview(filterView)
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        refreshHandle = viewModel.send(.refresh)
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        refreshHandle?.cancel()
    }
}
```

You can also consume state changes asynchronously via `for await state in viewModel.states { ... }`.
