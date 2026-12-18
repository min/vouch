# Verity

A native Swift 6 formal verification engine and formally verifiable MVI `StateMachine` + `ViewModel` architecture — zero external dependencies, zero JVM required.

## What is Verity?

Verity brings **model checking** (exhaustively exploring every reachable state and concurrent interleaving) directly into everyday Swift development across two decoupled layers:

1. **Verifiable App Runtime (`Verity`)** — A lightweight, composable MVI architecture (`StateMachine`, `AsyncWork`, `Compose`/`Scope`, `@Observable @MainActor ViewModel`, `ScopedViewModel`) built for both **SwiftUI** and **UIKit**. Reducers run synchronously on `@MainActor`, expensive `Work` runs off `@MainActor` by default, and parallel completions reconcile serially.
2. **Native Formal Verification Engine (`VerityTesting`, `VerityCore`, `VerityTranspiler`, `verity` CLI)** — A pure-Swift explicit-state model checker (BFS/DFS + Tarjan SCC weak/strong fairness liveness) that verifies your production `StateMachine`s directly inside `swift test`, transpiles Swift `actor`s (automatically splitting `async` methods at every `await` to expose reentrancy bugs), and checks standard `.tla`/`.cfg` specs.

## Why Verity?

### Unit tests check the scenarios you thought of. Verity checks the interleavings you didn't.

The hardest bugs in real apps aren't simple logic errors — they're **state & timing bugs**:
- A slow background response arrives out of order and overwrites fresher data.
- A user logs out or switches tabs while three requests are in flight, and a late completion resurrects stale state.
- A cancellation races with a background completion arriving a millisecond earlier.
- A multi-source screen degrades or retries into an infinite loading spinner.
- A Swift `actor` suspends at `await`, another task reenters and mutates state, and the first task resumes with stale assumptions.

Traditional unit tests have to guess these exact timings (often with flaky sleeps or mocks). With Verity, you state **what must always be true** (`Always` / `Never` invariants) and **what must eventually happen** (`Eventually` / `LeadsTo` liveness). Verity exhaustively explores *every* interleaving of user intents, parallel completions, out-of-order delivery, and cancel races — and if a bug exists, prints the **shortest counterexample trace** with field-level diffs and a ready-to-paste Swift regression test.

### Why not separate TLA+ specs?
- **No spec drift:** Hand-written TLA+ models quickly diverge from production code. With `Verity`, your **exact production `StateMachine`** is what gets verified (`@ProofIgnored` keeps runtime payloads like `[Order]` or `Date` out of the state space).
- **Zero app-binary bloat:** Your app target only imports `Verity`. The model checker (`VerityTesting`) lives exclusively in your test target.
- **Pure Swift 6, zero JVM:** Runs in milliseconds inside `swift test` and Xcode Test Navigator with strict Swift 6 concurrency and no external dependencies.
- **Self-verified:** Even `ViewModel`'s own FIFO reentrant dispatch, cancellation gate, `inFlightWork` mirror, and task termination are formally proved by Verity itself.

## Installation (Swift Package Manager)

Add `Verity` to your `Package.swift` (or via Xcode → **Add Package Dependencies**):

```swift
dependencies: [
    .package(url: "git@github.com:min/verity.git", branch: "main"),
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
