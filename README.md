<div align="center">

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="assets/verity-logo-dark.svg">
  <source media="(prefers-color-scheme: light)" srcset="assets/verity-logo-light.svg">
  <img alt="Verity — Formal Verification & MVI for Swift 6" src="assets/verity-logo-light.svg" width="380">
</picture>

<p>
  <strong>A native Swift 6 formal verification engine and formally verifiable MVI <code>StateMachine</code> + <code>ViewModel</code> architecture.</strong>
</p>

<p>
  <img src="https://img.shields.io/badge/Swift-6.0-F05138?style=flat-square&logo=swift&logoColor=white" alt="Swift 6.0">
  <img src="https://img.shields.io/badge/Platforms-iOS%2017+%20%7C%20macOS%2014+%20%7C%20visionOS%201+-0F172A?style=flat-square" alt="Platforms">
  <img src="https://img.shields.io/badge/Dependencies-Zero-34D399?style=flat-square" alt="Zero Dependencies">
  <img src="https://img.shields.io/badge/Coverage-95.9%25-6366F1?style=flat-square" alt="95.9% Coverage">
</p>

<p>
  <a href="#what-is-verity">What</a> ·
  <a href="#why-verity">Why</a> ·
  <a href="#at-a-glance">At a Glance</a> ·
  <a href="#modules">Modules</a> ·
  <a href="#installation">Installation</a> ·
  <a href="#documentation">Docs</a> ·
  <a href="#cli-quick-start">CLI</a>
</p>

</div>

---

## What is Verity?

Verity brings **model checking** — exhaustively exploring every reachable state and concurrent interleaving — directly into everyday Swift development across two cleanly decoupled layers:

```text
  App Target (ships in your binary)              Test Target (never ships in app)
  ─────────────────────────────────              ────────────────────────────────
  import Verity                                  import VerityTesting

  Intent ─▶ reduce(&state, intent:) ─▶ [Work]    machine.verify {
               ▲                          │          Action(...)
               │  reconcile on @MainActor ▼          Always / Never / LeadsTo
               └─── onSuccess / onFailure ┘      } ──▶ Exhaustive BFS/DFS + Liveness
```

1. **Verifiable App Runtime (`Verity`)** — A lightweight, composable MVI architecture (`StateMachine`, `AsyncWork`, `Compose`/`Scope`, `@Observable @MainActor ViewModel`, `ScopedViewModel`) built for both **SwiftUI** and **UIKit**. Reducers run synchronously on `@MainActor`, expensive `Work` runs off `@MainActor` by default, and parallel completions reconcile serially.
2. **Native Formal Verification Engine (`VerityTesting`, `VerityCore`, `VerityTranspiler`, `verity` CLI)** — A pure-Swift explicit-state model checker (BFS/DFS + Tarjan SCC weak/strong fairness liveness) that verifies your production `StateMachine`s directly inside `swift test`, transpiles Swift `actor`s (automatically splitting `async` methods at every `await` to expose reentrancy bugs), and checks standard `.tla`/`.cfg` specs.

---

## Why Verity?

### Unit tests check the scenarios you thought of. Verity checks the interleavings you didn't.

The hardest bugs in real apps aren't simple logic errors — they're **state and timing bugs**:

- A slow background response arrives out of order and overwrites fresher data.
- A user logs out or switches tabs while three requests are in flight, and a late completion resurrects stale state.
- A cancellation races with a background completion arriving a millisecond earlier.
- A multi-source screen degrades or retries into an infinite loading spinner.
- A Swift `actor` suspends at `await`, another task reenters and mutates state, and the first task resumes with stale assumptions.

| | Traditional Unit Tests | Verity Formal Proofs |
|---|---|---|
| **What you write** | Hand-picked input/output scenarios | Properties that must **always** (`Always`/`Never`) or **eventually** (`LeadsTo`) hold |
| **Concurrency & timing** | Fragile sleeps, mocks, or missed races | Exhaustively explores **every** interleaving, out-of-order completion, and cancel race |
| **When a bug exists** | Only caught if you wrote that exact test | Prints the **shortest counterexample trace**, field-level diffs, and a Swift regression test |
| **Spec drift** | — | **Zero** — verifies your exact production `StateMachine` (`@ProofIgnored` skips heavy payloads) |

### Design Principles

- **Zero app-binary overhead** — Your app target imports only `Verity`. The parser, transpiler, and model checker stay strictly in test targets or the CLI.
- **Strict Swift 6 concurrency** — Built with `-warnings-as-errors`, zero `@unchecked Sendable`, and zero external dependencies.
- **Self-verified** — `ViewModel`'s own FIFO reentrant dispatch, cancellation gate, `inFlightWork` mirror, and task termination are formally proved by Verity itself.

---

## At a Glance

### 1. Ship the `StateMachine` in your app (`import Verity`)

```swift
import Verity

let viewModel = ViewModel(DashboardMachine()) { operation in
    switch operation {
    case .fetchDashboard: try await api.fetchDashboard()
    case .filterItems(let filter): await filterEngine.apply(filter)
    }
}
```

### 2. Prove every interleaving in your tests (`import VerityTesting`)

```swift
import Testing
import VerityTesting

@Test func verifyDashboard() {
    let result = DashboardMachine().verify {
        Action(.refresh, when: { $0.phase != .loading }, maxTimes: 2)
        Action(anyOf: [.selectFilter(.all), .selectFilter(.active)], maxTimes: 2)

        Always("settledFilterMatchesSelection") {
            $0.isFiltering || $0.displayedFilter == nil || $0.displayedFilter == $0.filter
        }
        Never("displayedFilterDuringFailure") {
            $0.phase == .failed && $0.displayedFilter != nil
        }
        LeadsTo("loadingAlwaysSettles", from: { $0.phase == .loading }, to: { $0.phase != .loading })
        Options(allowCancelRaces: true)
    }
    #expect(result.passed, "\(result.report)")
}
```

### 3. Get minimal counterexample traces when a race exists

```text
FAIL  BuggyFeedMachine
      Invariant violated: loggedOutClearsItems
      Trace (3 steps):
      1. [Init]               isLoggedIn = true, phase = idle, hasItems = false
      2. [User] tapRefresh    * phase = loading
      3. [User] tapLogout     * isLoggedIn = false, * phase = idle
      4. [Work] fetchDone     * hasItems = true    <-- late response resurrected stale data!
```

---

## Modules

| Product | Layer | Purpose | Dependencies |
|---|---|---|---|
| **`Verity`** | App target | `StateMachine`, `AsyncWork`, `Executor`, `@ProofIgnored`, `Compose`/`Scope`/`CaseLens`, `@Observable @MainActor ViewModel`, `ScopedViewModel`, `IntentHandle`, UIKit `observe`/`AsyncStream`, SwiftUI `binding` | None |
| **`VerityTesting`** | Test target | `machine.verify { ... }` (`@ProofBuilder`: `Action`, `Always`, `Never`, `Eventually`, `LeadsTo`, `OnWork`, `Options`), field-level diff traces, action coverage reports | `Verity`, `VerityCore` |
| **`VerityCore`** | Engine | Standalone TLA+ lexer, parser (column-aligned `/\` & `\/`), `.cfg` parser, evaluator, BFS/DFS model checker, Tarjan SCC liveness/fairness (`WF`/`SF`), coverage reports | None |
| **`VerityTranspiler`** | Engine | Swift-to-TLA+ transpiler (`struct`, `enum`, `actor`, `choose`/`either`) + automatic `actor` `async`/`await` reentrancy splitting | `VerityCore` |
| **`VerityChecker`** | Engine | High-level facade (`VerityCheck.checkSwift`, `checkTLA`, `transpileSwift`) + `EmbeddedModelChecker` | `VerityCore`, `VerityTranspiler` |
| **`verity`** | CLI | Standalone executable (`check`, `transpile`, `--coverage`, `--emit-tla`, `--emit-test`, `--format json`) | `VerityCore`, `VerityTranspiler`, `VerityChecker` |

---

## Installation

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

---

## Documentation

| Guide | Covers |
|---|---|
| [Architecture (`Verity`)](docs/Architecture.md) | `StateMachine`, `ViewModel`, `AsyncWork`, `@ProofIgnored`, `Compose`/`Scope` |
| [Writing Proofs (`VerityTesting`)](docs/WritingProofs.md) | `@ProofBuilder`, `Action`, `Always`/`Never`/`LeadsTo`, cancel races, coverage reports |
| [SwiftUI & UIKit Integration](docs/UIKitAndSwiftUI.md) | `@Observable`, `binding`, `UIViewController`/`UIView` `observe`, `ScopedViewModel` |
| [CLI, Swift Actors & TLA+](docs/CLIAndTLA.md) | `verity` CLI, `actor` `await` reentrancy splitting, raw `.tla`/`.cfg` checking |

---

## CLI Quick Start

```bash
# Run all test suites (57 tests, strict Swift 6)
swift test

# Check a top-level Swift spec and emit a regression test on failure
swift run verity Examples/Counter.swift --emit-test

# Catch a Swift actor async/await reentrancy bug automatically
swift run verity Examples/TokenRefreshActor.swift

# Verify the fixed actor is reentrancy-safe
swift run verity Examples/TokenRefreshActorFixed.swift

# Check raw .tla + .cfg specs with action coverage
swift run verity Examples/DieHard.tla --coverage
swift run verity Examples/Mutex.tla --coverage

# Inspect generated .tla and .cfg output
swift run verity transpile Examples/TokenRefreshActor.swift
```
