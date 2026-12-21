# SwiftUI & UIKit Integration

`ViewModel<M>` and `ScopedViewModel<State, Intent>` are `@MainActor`, `@dynamicMemberLookup`, and Swift 6 strict-concurrency compliant.

## SwiftUI (iOS 17+ / macOS 14+)

`ViewModel` conforms to `@Observable` and tracks every `Equatable` property you read via `vm.someField` (stored properties, computed properties, `@ProofIgnored` payloads, and `@SharedValue` boxes) **per field automatically with zero macros**, so reading `vm.isLoading` does not re-render `body` when `vm.draft` changes:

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

## UIKit (`UIViewController` & `UIView`) & AppKit (`NSViewController` & `NSView`)

Call `observeState { ... }` directly on any `UIViewController` / `UIView` (or `NSViewController` / `NSView`) to track every property your render method reads — including computed properties, multiple `ViewModel`s, `ScopedViewModel`s, and `@ProofIgnored` fields — with automatic per-field granularity, same-turn coalescing, and automatic cancellation on `deinit`. Capture `self` weakly in the closure, as below: the observation is owned by the view or controller, so a strong capture is a retain cycle and `deinit` never runs.

```swift
final class DashboardViewController: UIViewController {
    private let viewModel: ViewModel<DashboardMachine>
    private var refreshHandle: IntentHandle?

    override func viewDidLoad() {
        super.viewDidLoad()

        // Re-runs on @MainActor ONLY when `phase` or `canRefresh` actually change;
        // automatically cancelled when this view controller deallocates.
        observeState { [weak self] in
            guard let self else { return }
            self.render(phase: self.viewModel.phase, canRefresh: self.viewModel.canRefresh)
        }

        // Pass a focused slice to a reusable UIView (also preserves per-field tracking)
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

Outside a view/controller, use the top-level `observeState { ... }` function (store the returned `ObservationToken` via `.store(in: &observations)`), explicit `viewModel.observe(\.phase) { ... }`, or `for await state in viewModel.states { ... }`.

## Navigation, Alerts, Form Bindings & Granular Observation

- **Presentation & Stack Bindings (SwiftUI)**: Use `vm.presentationBinding(state:intent:onDismiss:)` with `.sheet(item:)` / `.popover(item:)` / `.fullScreenCover(item:)`, `vm.stackPathBinding(state:popToCount:)` with `NavigationStack(path:)`, and `vm.scopeIfPresent` / `vm.scopeIfCase` / `vm.scopeForEach` / `vm.scopeStackElement` for dynamic child projections.
- **Alerts & Confirmation Dialogs**: Drive SwiftUI alerts and action sheets from `AlertState` / `ConfirmationDialogState` using `vm.alertBinding(_:onDismiss:)`, `vm.confirmationDialogBinding(_:onDismiss:)`, `.verityAlert(_:onAction:)`, and `.verityConfirmationDialog(_:onAction:)`.
- **Single-Intent Form Bindings (`BindingUpdate`)**: Route any number of form fields through one `case binding(BindingUpdate<State>)` intent with `vm.binding(\.name, via: Intent.binding)` while staying `Hashable & Sendable` for formal proofs.
- **Granular Per-Field Observation (Zero Macros Built In)**: Reading any `Equatable` property on `ViewModel` or `ScopedViewModel` (stored, computed, `@ProofIgnored`, or `@SharedValue`) automatically tracks per-field dependencies with zero macros. Optional `@ObservableState` (from `VerityMacros`) and `vm.slice(\.field)` (`StateSlice`) remain supported as well.

## Scoped View Models

`scope(state:intent:)` can be chained (`vm.scope(...).scope(...)`); each scope resolves through the root `ViewModel`, which it holds weakly. If the root is released, a scope keeps returning the last state it saw, ignores `send`, and its `states` stream finishes.

`scopeIfPresent(state:intent:)` scopes to an optional child and returns `nil` while it is absent. It is available on both `ViewModel` and `ScopedViewModel`. Once created, the scope keeps returning the last non-`nil` child state after the parent clears it, so a sheet that is animating away can still render.