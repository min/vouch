<div align="center">

<img alt="Verity" src="assets/verity-icon.png" width="144" height="144">

<h1>Verity</h1>

<p>
  <strong>Formal verification and proofs for Swift 6 — write your feature's state and async logic once, run it in SwiftUI or UIKit, and formally prove your <code>Intent</code>s and invariants in <code>swift test</code>.</strong>
</p>

<p>
  <img src="https://img.shields.io/badge/Swift-6.0-F05138?style=flat-square&logo=swift&logoColor=white" alt="Swift 6.0">
  <img src="https://img.shields.io/badge/Platforms-iOS%2017+%20%7C%20macOS%2014+%20%7C%20visionOS%201+-0F172A?style=flat-square" alt="Platforms">
  <img src="https://img.shields.io/badge/Dependencies-Zero-34D399?style=flat-square" alt="Zero Dependencies">
  <img src="https://img.shields.io/badge/Coverage-94.5%25-6366F1?style=flat-square" alt="94.5% Coverage">
</p>

<p>
  <a href="#what-is-verity">What</a> ·
  <a href="#why-verity">Why</a> ·
  <a href="#how-it-works">How It Works</a> ·
  <a href="#how-verity-proves-your-code">Under the Hood</a> ·
  <a href="#modules">Modules</a> ·
  <a href="#installation">Installation</a> ·
  <a href="#documentation">Docs</a> ·
  <a href="#cli-quick-start">CLI</a>
</p>

</div>

---

## What is Verity?

Verity brings **formal verification** (exhaustive model checking) and **formal proofs** directly into everyday Swift 6 development — without maintaining a separate spec file that drifts from production code.

Most hard app bugs happen when **state updates** and **async tasks** (network requests, background work, cancellations) collide in unexpected orders. Verity separates **what your feature should do** from **actually running async tasks** so the exact same code can both power your UI and be formally proved:

<p align="center">
  <img alt="Verity overview — Your Feature Logic runs live in your SwiftUI/UIKit app and is formally proved in swift test" src="assets/verity-architecture.png" width="600">
</p>

1. **Describe your feature's rules once (`StateMachine`)** — Define the `Intent`s (user or system events like `.refresh`, `.selectFilter`, or `.logout`) your feature accepts, how state updates immediately, and what async tasks should run. No `Task {}` or networking code lives here.
2. **Run it live in your app (`ViewModel`)** — Drives SwiftUI (`@Observable`, two-way bindings) or UIKit (`observe`, `AsyncStream`), runs heavy tasks off the main thread automatically, cancels stale work, and applies results back on the main thread one at a time.
3. **Write formal proofs in tests (`VerityTesting`)** — Inside `swift test`, declare which `Intent`s can fire along with **safety invariants** (rules that must always hold) and **liveness properties** (things that must eventually finish). Verity exhaustively explores **every reachable order** of those `Intent`s, late/out-of-order async responses, failures, and mid-flight cancellations — without UI tests, sleeps, or flaky mocks.

Beyond app features, Verity also ships a standalone **native TLA+ model checker and Swift `actor` transpiler** (`VerityCore`, `VerityTranspiler`, `verity` CLI) for formal proofs of concurrent algorithms, Swift `actor` `await` reentrancy, and standard `.tla`/`.cfg` specs.

---

## Why Verity?

### Unit tests check examples. Formal proofs check every reachable interleaving.

<p align="center">
  <img alt="Unit Tests vs. Verity Formal Proofs — one scripted path vs. every reachable order of declared intents, late responses, and mid-flight cancels" src="assets/verity-verification-flow.png" width="600">
</p>

The hardest bugs to catch in real apps aren't simple logic errors — they're **timing and concurrency bugs**:

- A slow network response arrives late and overwrites newer data.
- A user logs out while three requests are in flight, and a late completion puts stale data back on screen.
- A cancellation arrives a millisecond after a background task already finished.
- A partial error or retry leaves a loading spinner stuck forever.
- A Swift `actor` suspends at `await`, another task enters and changes state, and the first task resumes with stale assumptions.

| | Traditional Unit Tests | Verity Formal Proofs |
|---|---|---|
| **What you write** | Step-by-step scripted scenarios | Formal **invariants** that must always hold (e.g., *"never show data after logout"*) and **liveness** properties that must eventually hold (e.g., *"loading always finishes"*) |
| **Async & timing edge cases** | Easy to miss or flaky with timers | Exhaustively explores **every reachable order** of your declared `Intent`s, late or failed async responses, and cancellations within your proof bounds |
| **When a bug exists** | Only caught if you scripted that exact sequence | Prints the **shortest counterexample trace** to reproduce it (plus a ready-to-paste Swift test) |
| **Spec drift** | — | **Zero** — proves your **real production feature logic** directly instead of a separate model |

### Built for Production Swift Apps

- **Zero app-binary bloat** — Your app target imports only `Verity`. The verification engine (`VerityTesting`) lives exclusively in your test target.
- **Works with SwiftUI & UIKit** — Native `@Observable` + `Binding` support for SwiftUI, and deduplicated `observe` / `AsyncStream` APIs for `UIViewController` and `UIView`.
- **Strict Swift 6, zero dependencies** — Builds cleanly with `-warnings-as-errors`, zero `@unchecked Sendable`, and zero third-party packages.
- **Self-verified** — `ViewModel`'s own reentrant dispatch, cancellation gate, and task cleanup are formally proved by Verity itself.

---

## How It Works

### 1. Hook up your feature in your app (`import Verity`)

Your `StateMachine` handles state transitions synchronously on the main thread, and `ViewModel` executes any returned async tasks in the background:

```swift
import Verity

let viewModel = ViewModel(DashboardMachine()) { task in
    switch task {
    case .fetchDashboard: try await api.fetchDashboard()
    case .filterItems(let filter): await filterEngine.apply(filter)
    }
}
```

### 2. Write a formal proof in your tests (`import VerityTesting`)

Instead of scripting one happy path, declare which `Intent`s can fire (and how many times) alongside the **invariants** and **liveness** rules your proof must satisfy:

```swift
import Testing
import VerityTesting

@Test func verifyDashboard() {
    let result = DashboardMachine().verify {
        // Declared intents to explore (with preconditions & bounds)
        allow(.refresh)
            .unless(\.phase == .loading)
            .upTo(2)

        allow(each: DashboardMachine.Filter.self, via: DashboardMachine.Intent.selectFilter)
            .upTo(2)

        // Rules that must ALWAYS hold (across every timing & order)
        whenever(!\.isFiltering && \.displayedFilter != nil)
            .mustHold("settled filter matches selection", \.displayedFilter == \.filter)

        whenever(\.phase == .failed)
            .mustNotHold("no filter shown during failure", \.displayedFilter != nil)

        neverDecreases("generation is monotonic", \.generation)

        // Rules that must EVENTUALLY happen (no stuck spinners)
        whenever(\.phase == .loading)
            .mustEventually("loading settles", \.phase != .loading)

        eventuallyFinishes("filtering settles", \.isFiltering)

        // Anti-vacuity checks & background cancellation-race exploration
        mustReach("loaded", \.phase == .loaded)
        simulateCancelRaces()
        requireFullCoverage()
    }
    #expect(result.passed, "\(result.report)")
}
```

### 3. When a proof fails, Verity prints the shortest counterexample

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

## How Verity Proves Your Code

Under the hood, Verity uses **explicit-state model checking** — the same technique behind TLA+/TLC, running natively in Swift without mocking timers or guessing schedules:

1. **Models the exact runtime as a state graph** — Every node in the search graph is a snapshot of `(state, inFlightWork)`. Starting from `initialState`, Verity branches on every legal next step:
   - dispatching any declared `Intent` whose precondition (`.when` / `.unless`) and `.upTo` budget allow it,
   - completing **any** currently in-flight `Work` item in **any** order with **any** of its possible outcomes (e.g., `onSuccess` vs. `onFailure`), and
   - cancelling an in-flight intent — including simulating a late background response racing with cancellation when `simulateCancelRaces()` is enabled.
2. **Proves safety & transition invariants via BFS** — Verity explores every distinct reachable snapshot (deduplicating via Swift `Hashable`) and evaluates every `always` / `never` / `whenever(...).mustHold` state invariant on every node, plus every `neverDecreases` / `neverIncreases` / `onEveryTransition` invariant on every edge. Because breadth-first search explores by depth, any violation automatically yields the **shortest possible counterexample trace** with `Mirror` field-level diffs. Heavy runtime payloads wrapped in `@ProofIgnored` are excluded from `Equatable`/`Hashable` so real production types stay out of the state space.
3. **Proves liveness via cycle detection (Tarjan SCC)** — Safety checks that *nothing bad ever happens*; liveness (`eventually`, `eventuallyFinishes`, `whenever(...).mustEventually`, `alwaysEventually`) checks that *something good eventually happens* (such as a spinner always settling). Once the reachable graph is built, Verity runs Tarjan's strongly connected components algorithm under fairness constraints to find any dead-end state or infinite loop that never satisfies the property — producing a lasso trace showing the exact loop.
4. **Proves Swift `actor` reentrancy (`VerityTranspiler` + `VerityCore`)** — For standalone Swift `actor` specs, Verity parses each `async` method and automatically splits it at every `await` suspension point into atomic program-counter (`pc`) steps with persisted local variables, then exhaustively checks all concurrent task interleavings (`@Tasks(N)`) on its native TLA+ engine.
5. **Prevents vacuous proofs (`mustReach` & `requireFullCoverage`)** — Every run tracks how often each declared `Intent` and `Work` outcome was exercised, flags unreachable/dead actions, and can fail the proof automatically if an expected state or declared intent was never reached.

> **What a passing proof guarantees:** Within your declared `Intent` set, `Work` outcomes, and exploration bounds (`maxTimes`, `maxStates`), **no interleaving** can violate your invariants or get trapped in an unfair liveness cycle.

---

## Modules

Verity is split into focused SwiftPM products — most apps only need **`Verity`** (in the app target) and **`VerityTesting`** (in tests). The lower-level TLA+ and Swift `actor` verification engine is also available standalone.

| Product | Where to Use | Purpose | Dependencies |
|---|---|---|---|
| **`Verity`** | App target | `StateMachine`, `AsyncWork` (`.run`/`.throwing`/`.branching`/`.stream`/`.debounced`), `VerityClock`/`TestClock`, `@ProofIgnored`, `Compose`/`Scope`/`IfPresent`/`IfCase`/`ForEachChild`/`ForEachStack`, `IdentifiedList`, `NavigationPathState`, `AlertState`/`ConfirmationDialogState`, `BindingUpdate`, `StateSlice`, `@Service` (`\.clock`, `\.dismiss`), `SharedBox`/`@SharedValue`, `.printChanges`/`.signpost`, `ViewModel` | None |
| **`VerityTesting`** | Test target | `machine.verify { ... }` zero-`$0` fluent proof DSL, state-space cardinality advisor, `TestDriver` (`receive(case:)`, `.full`/`.off` exhaustivity), field-level diff traces, and coverage enforcement | `Verity`, `VerityCore` |
| **`VerityMacros`** | Optional | `@CaseLenses` (`CaseLens` + `is<Case>` predicates) and `@ObservableState` (per-field SwiftUI `Observation` tracking) | `Verity`, `swift-syntax` |
| **`VerityCore`** | Standalone engine | Pure-Swift TLA+ parser, evaluator, BFS/DFS model checker, liveness/fairness checker (`WF`/`SF`), and coverage reports | None |
| **`VerityTranspiler`** | Standalone engine | Swift-to-TLA+ transpiler (`struct`, `enum`, `actor`, `choose`/`either`) with automatic `actor` `async`/`await` reentrancy splitting | `VerityCore` |
| **`VerityChecker`** | Standalone engine | High-level verification API (`VerityCheck.checkSwift`, `checkTLA`, `transpileSwift`) + `EmbeddedModelChecker` | `VerityCore`, `VerityTranspiler` |
| **`verity`** | CLI | Command-line tool (`check`, `transpile`, `--coverage`, `--emit-tla`, `--emit-test`, `--format json`) | `VerityCore`, `VerityTranspiler`, `VerityChecker` |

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
| [Architecture (`Verity`)](docs/Architecture.md) | `StateMachine`, `ViewModel`, `AsyncWork`, `@ProofIgnored`, composing features with `Compose` & `Scope` |
| [Writing Proofs (`VerityTesting`)](docs/WritingProofs.md) | Zero-`$0` fluent DSL (`allow`, `whenever`, `KeyPath` predicates), `neverDecreases`, `mustReach`, `ProofGroup`, cancel races, coverage |
| [SwiftUI & UIKit Integration](docs/UIKitAndSwiftUI.md) | `@Observable`, `binding`, `UIViewController`/`UIView` `observe`, `ScopedViewModel` |
| [CLI, Swift Actors & TLA+](docs/CLIAndTLA.md) | `verity` CLI, catching Swift `actor` `await` reentrancy bugs, raw `.tla`/`.cfg` specs |

---

## CLI Quick Start

```bash
# Run all test suites (90 tests, strict Swift 6)
swift test

# Check a standalone Swift spec and emit a regression test on failure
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
