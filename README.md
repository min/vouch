# Verity

A native Swift 6 formal verification engine and formally verifiable MVI `StateMachine` + `ViewModel` architecture — zero external dependencies, zero JVM required.

## Installation (Swift Package Manager)

Add `Verity` to your `Package.swift` (or via Xcode → **Add Package Dependencies**):

```swift
dependencies: [
    .package(url: "git@github.com:<org>/verity.git", branch: "main"),
],
targets: [
    .target(
        name: "MyApp",
        dependencies: [
            .product(name: "Verity", package: "verity"),
        ]
    ),
    .testTarget(
        name: "MyAppTests",
        dependencies: [
            "MyApp",
            .product(name: "VerityTesting", package: "verity"),
        ]
    ),
]
```

## Modules

| Product | Purpose | Dependencies |
|---|---|---|
| **`Verity`** | Lightweight app-target MVI runtime: `StateMachine`, `AsyncWork`, `Executor`, `@ProofIgnored`, `Compose`/`Scope`/`CaseLens`, `@Observable @MainActor ViewModel`, `ScopedViewModel`, `IntentHandle`, UIKit `observe`/`AsyncStream`, SwiftUI `binding` | None (zero parser/model-checker in app binary) |
| **`VerityTesting`** | Test-target formal proof checker: `machine.verify { ... }` (`@ProofBuilder`: `Action`, `Always`, `Never`, `Eventually`, `LeadsTo`, `OnWork`, `Options(allowCancelRaces:)`) + field-level diff traces + coverage reports | `Verity`, `VerityCore` |
| **`VerityCore`** | Standalone TLA+ lexer, parser (column-aligned `/\` & `\/`), `.cfg` parser, evaluator, BFS/DFS model checker, Tarjan SCC liveness/fairness (`WF`/`SF`), and action coverage reports | None |
| **`VerityTranspiler`** | Swift-to-TLA+ transpiler (`struct`, `enum`, `actor`, `choose`/`either`) + automatic `actor` `async`/`await` reentrancy splitting | `VerityCore` |
| **`VerityChecker`** | High-level verification facade (`VerityCheck.checkSwift`, `VerityCheck.checkTLA`, `VerityCheck.transpileSwift`) + `EmbeddedModelChecker` | `VerityCore`, `VerityTranspiler` |
| **`verity`** | Standalone CLI (`check`, `transpile`, `--coverage`, `--emit-tla`, `--emit-test`, `--format json`) | `VerityCore`, `VerityTranspiler`, `VerityChecker` |

## App Architecture & Formal Proofs (`Verity` + `VerityTesting`)

In your **app target**, import only `Verity`:
```swift
import Verity

let viewModel = ViewModel(FeedMachine()) { work in
    ...
}
```

In your **test target**, import `VerityTesting` to exhaustively verify the exact same `StateMachine`:
```swift
import Testing
import VerityTesting

@Test func verifyDashboard() {
    let result = DashboardMachine().verify {
        Action(.refresh, when: { $0.phase != .loading }, maxTimes: 2)
        Action(anyOf: [.selectFilter(.all), .selectFilter(.active)], maxTimes: 2)

        Always("settledFilterMatchesSelection") { $0.isFiltering || $0.displayedFilter == nil || $0.displayedFilter == $0.filter }
        Never("displayedFilterDuringFailure")   { $0.phase == .failed && $0.displayedFilter != nil }
        LeadsTo("loadingAlwaysSettles", from: { $0.phase == .loading }, to: { $0.phase != .loading })
        Options(allowCancelRaces: true)
    }
    #expect(result.passed, "\(result.report)")
}
```

## Documentation

- [Architecture (`Verity`)](docs/Architecture.md) — `StateMachine`, `ViewModel`, `AsyncWork`, `@ProofIgnored`, `Compose`/`Scope`
- [Writing Proofs (`VerityTesting`)](docs/WritingProofs.md) — `@ProofBuilder`, `Action`, `Always`/`Never`/`LeadsTo`, cancel races, coverage reports
- [SwiftUI & UIKit Integration](docs/UIKitAndSwiftUI.md) — `@Observable`, `binding`, `UIViewController`/`UIView` `observe`, `ScopedViewModel`
- [CLI, Swift Actors & TLA+](docs/CLIAndTLA.md) — `verity` CLI, `actor` `await` reentrancy splitting, raw `.tla`/`.cfg` checking

## Quick Start (CLI)

```bash
# Run all test suites
swift test

# Check a top-level Swift spec
swift run verity Examples/Counter.swift --emit-test

# Catch a Swift actor async/await reentrancy bug
swift run verity Examples/TokenRefreshActor.swift

# Verify the fixed actor is reentrancy-safe
swift run verity Examples/TokenRefreshActorFixed.swift

# Check raw .tla + .cfg specs with action coverage report
swift run verity Examples/DieHard.tla --coverage
swift run verity Examples/Mutex.tla --coverage

# Inspect generated .tla and .cfg output
swift run verity transpile Examples/TokenRefreshActor.swift
```
