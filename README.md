<div align="center">

<img alt="Verity" src="assets/verity-icon.png" width="144" height="144">

<h1>Verity</h1>

<p>
  <strong>Formal verification and proofs for Swift 6 — write your feature's state and async logic once, run it in SwiftUI or UIKit, and formally prove your <code>Intent</code>s and invariants in <code>swift test</code>.</strong>
</p>

<p>
  <img src="https://img.shields.io/badge/Swift-6.0-F05138?style=flat-square&logo=swift&logoColor=white" alt="Swift 6.0">
  <img src="https://img.shields.io/badge/Platforms-iOS%2017+%20%7C%20macOS%2014+%20%7C%20visionOS%201+-0F172A?style=flat-square" alt="Platforms">
  <img src="https://img.shields.io/badge/Core%20targets-zero%20dependencies-34D399?style=flat-square" alt="Core targets have zero dependencies">
  <img src="https://img.shields.io/badge/License-MIT-0F172A?style=flat-square" alt="MIT License">
  <img src="https://img.shields.io/badge/Coverage-96.7%25-6366F1?style=flat-square" alt="96.7% Coverage">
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

Beyond app features, Verity also ships an **experimental** standalone TLA+ model checker and Swift `actor` transpiler (`VerityCore`, `VerityTranspiler`, `verity` CLI) for checking concurrent algorithms, Swift `actor` `await` reentrancy, and `.tla`/`.cfg` specs. The transpiler accepts a small, documented subset of Swift and rejects the rest; the TLA+ engine is checked against the reference TLC model checker on a corpus of specs in CI, which shows agreement on that corpus and not on TLA+ in general ([details](docs/CLIAndTLA.md#conformance-with-tlc)).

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
| **When a bug exists** | Only caught if you scripted that exact sequence | Prints the **shortest counterexample trace** to reproduce it (under the default BFS search), plus a Swift skeleton that replays the trace |
| **Spec drift** | — | **Zero** — proves your **real production feature logic** directly instead of a separate model |

### Built for Production Swift Apps

- **Zero app-binary bloat** — Your app target imports only `Verity`. The verification engine (`VerityTesting`) lives exclusively in your test target.
- **Works with SwiftUI & UIKit** — Native `@Observable` + `Binding` support for SwiftUI, and deduplicated `observe` / `AsyncStream` APIs for `UIViewController` and `UIView`.
- **Strict Swift 6, dependency-free core** — Builds cleanly with `-warnings-as-errors` and zero `@unchecked Sendable`. `Verity`, `VerityTesting`, and the engine targets link no third-party code; the package declares `swift-syntax` only for the optional `VerityMacros` product (SwiftPM still resolves it when you add the package).
- **Self-checked** — This repo's test suite uses Verity to exhaustively check a hand-written model of `ViewModel`'s reentrant dispatch, cancellation gate, and task cleanup (safety properties of the model, not of the `ViewModel` source itself), alongside tests of the live `ViewModel`.

---

## How It Works

### 1. Hook up your feature in your app (`import Verity`)

Your `StateMachine` handles state transitions synchronously on the main thread, and `ViewModel` executes any returned async tasks in the background:

```swift
import Verity

let viewModel = ViewModel(DashboardMachine()) { task in
    switch task {
    case .fetchDashboard: try await api.fetchDashboard()
    case .filterItems(let filter, _): await filterEngine.run(filter)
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
FAIL  BuggyFeedMachine — INVARIANT VIOLATED: noDataWhenLoggedOut
      12 distinct states, 12 transitions (1.46ms)

Counterexample trace (4 states):
  State 1: <Init>
     phase = idle
     isLoggedIn = true
     activeRequestID = 0
     displayedVersion = 0
  State 2: <user: tapRefresh>
   * phase: idle -> loading
   * activeRequestID: 0 -> 1
   * inFlight = [fetchFeed(requestID: 1)]
  State 3: <user: tapLogout>
   * phase: loading -> idle
   * isLoggedIn: true -> false
     inFlight = [fetchFeed(requestID: 1)]
  State 4: <work fetchFeed(requestID: 1) -> fetchSucceeded(requestID: 1)>
   * phase: idle -> loaded
   * displayedVersion: 0 -> 1
   * inFlight = []
```

Lines marked `*` are the fields that changed in that step. Here the late `fetchSucceeded` put data back on screen after logout.

---

## How Verity Proves Your Code

### How a proof is generated from your code

There is no separate spec and no code generation. A proof is your own `reduce` function, called on every state the feature can reach. Take a small machine:

```swift
struct FeedMachine: StateMachine {
    enum Phase: Hashable, Sendable { case idle, loading, loaded, failed }
    struct State: Hashable, Sendable { var phase = Phase.idle }
    enum Intent: Hashable, Sendable { case refresh, loaded, failed }
    typealias Work = AsyncWork<String, Intent>
    let initialState = State()

    func reduce(_ state: inout State, intent: Intent) -> [Work] {
        switch intent {
        case .refresh:
            state.phase = .loading
            return [.throwing("fetch", onSuccess: .loaded, onFailure: .failed)]
        case .loaded: state.phase = .loaded; return []
        case .failed: state.phase = .failed; return []
        }
    }
}
```

and a proof that declares `allow(.refresh).unless(\.phase == .loading).upTo(1)`. Verity builds this graph, where each node is a **snapshot**: your `State`, the bag of work currently in flight, and how much of each `.upTo` budget is used.

```text
(idle, in flight: —)
   └─ user: refresh ─────────────▶ (loading, in flight: fetch)
                                      ├─ work: fetch succeeds ─▶ (loaded, in flight: —)
                                      └─ work: fetch fails ────▶ (failed, in flight: —)
```

From every snapshot, Verity generates each possible next step by calling your code:

1. **An allowed intent fires.** For each `allow(...)` rule whose `.when` / `.unless` holds and whose `.upTo` budget remains, it calls `reduce(&state, intent:)`. The work items `reduce` returns are added to the in-flight bag, and anything your machine's `shouldCancel` or a cancel group supersedes is removed, exactly as `ViewModel` does at runtime.
2. **An in-flight work item completes.** For each item in the bag and each outcome it declares (`onSuccess` and `onFailure` above), it removes the item and calls `reduce` with that outcome. Any item can complete at any time, which is what produces late and out-of-order responses. A stream emits without leaving the bag; a *finite* stream (`.stream(_:emits:onSuccess:onFailure:)`, for example a server-sent reply) also has terminal outcomes that end it.
3. **An in-flight intent is cancelled.** If the machine declares a `cancellationIntent`, it drops that intent's work and dispatches it. `simulateCancelRaces()` adds the case where the result was already on its way when the cancel landed.

Two snapshots with equal keys are the same node, so the search ends when no step produces a new snapshot. The key is the state itself when `State` is `Hashable`, or the compact `ProofKey` you project it onto when it is not (see below). Your rules are then evaluated on that graph:

- **Safety** (`always`, `never`, `whenever(...).mustHold`) is checked on every generated state, and **transition rules** (`neverDecreases`, `onEveryTransition`) on every edge. The default breadth-first search finds the shortest path to a violation.
- **Liveness** (`mustEventually`, `eventuallyFinishes`, `eventually`, `alwaysEventually`) is checked by finding cycles (Tarjan SCC) and dead ends that never satisfy the property. A cycle only counts if it is *fair*: ordinary work that stays in flight is assumed to complete eventually, so a loop that merely ignores a pending response is not a counterexample.
- **Anti-vacuity** (`mustReach`, `requireFullCoverage`) fails the proof if an expected state was never reached or a declared intent never had any effect.

The standalone engine works the same way one level down: for a Swift `actor` spec, `VerityTranspiler` splits each `async` method at its statement-level `await`s into atomic program-counter steps, and `VerityCore` explores every interleaving of `@Tasks(N)` concurrent callers.

### What a pass means, and what it does not

> **A passing proof guarantees:** for the intents you declared, the outcomes your work declares, and the `.upTo` budgets you set, **no ordering** of intents, completions, and cancellations violates your invariants or gets stuck in a fair cycle that never satisfies a liveness rule.

- **A pass is exhaustive or it is not a pass.** If `maxStates`, `maxDepth`, or `maxInFlightWork` cuts the search short, `result.passed` is `false` and liveness is reported as not checked. Opt in with `allowBoundedExploration()` to accept a bounded check; the report is then headed `PASS (BOUNDED CHECK - NOT A PROOF)`. The CLI prints `INCOMPLETE` and exits with code 3.
- **Only declared behaviour is explored.** An intent you did not `allow`, or an outcome your work does not declare, is not part of the proof.
- **A sliced proof proves the slice.** `ignoreWork`, `sliceWork`, `sliceTerminalWork`, and `ignoreExternalCancellations()` let a large machine be proved in focused parts by leaving out completions or cancellations. The result then has `isExhaustive == false` and the report carries a `NOTE` naming what was left out.
- **Dynamic work is assumed, not checked.** `.dynamic` and `.dynamicStream` work declares no outcomes, so a proof must supply them (`sliceWork`, `ignoreWork`, `onWork`) and the runtime cannot check what is delivered. Such a result carries `.dynamicWorkOutcomesAssumed`, is not exhaustive, and says so in its report. `.fireAndForget` work is modelled exactly.
- **A `ProofKey` is an abstraction you vouch for.** For data-heavy state (message lists, free text) you can give the machine a compact `ProofKey` so `State` only needs `Equatable`. States with the same key are explored once, so the key must hold everything the reducer branches on. When states that differ were merged under one key, the report says how many (`result.projectedStatesMerged`).
- **`@ProofIgnored` fields are outside the proof.** They are excluded from state identity. Invariants that read them are still evaluated on every generated state, but if your reducer *branches* on an ignored field, only the first value seen is explored. Keep control flow on ordinary fields.
- **Streams are not assumed to emit.** A liveness rule that depends on a stream delivering something fails. Stream emissions are explored up to `maxStreamEmissions` (default 2) per stream, which the report notes.
- **Cancelling without a `cancellationIntent`** (`cancelAllWork()`, or `cancel(_:)` on a machine that declares none) is explored only when you add `simulateSilentCancellation()`.
- **The work itself is not executed.** The proof covers your state logic for every outcome; that your network call really produces one of the declared outcomes is up to the handler you pass to `ViewModel`. Where the runtime can see a handler break that contract (an undeclared outcome, single-shot work or a finite stream that ends without delivering one), it reports a runtime issue through `\.runtimeIssue` instead of staying silent.
- **The actor transpiler accepts a subset of Swift** and rejects everything else with an error instead of guessing. See [CLI, Swift Actors & TLA+](docs/CLIAndTLA.md) for the list.

---

## Modules

Verity is split into focused SwiftPM products — most apps only need **`Verity`** (in the app target) and **`VerityTesting`** (in tests). The lower-level TLA+ and Swift `actor` verification engine is also available standalone and is experimental. Its answers are compared with the reference TLC model checker on a corpus of specs in CI ([how](docs/CLIAndTLA.md#conformance-with-tlc)).

| Product | Where to Use | Purpose | Dependencies |
|---|---|---|---|
| **`Verity`** | App target | `StateMachine`, `AsyncWork` (`.run`/`.throwing`/`.branching`/`.stream`/`.debounced`), `VerityClock`/`TestClock`, `@ProofIgnored`, `Compose`/`Scope`/`IfPresent`/`IfCase`/`ForEachChild`/`ForEachStack`, `IdentifiedList`, `NavigationPathState`, `AlertState`/`ConfirmationDialogState`, `BindingUpdate`, `StateSlice`, `@Service` (`\.clock`, `\.dismiss`), `SharedBox`/`@SharedValue`, `.printChanges`/`.signpost`, `ViewModel` | None |
| **`VerityTesting`** | Test target | `machine.verify { ... }` zero-`$0` fluent proof DSL, state-space cardinality advisor, `TestDriver` (`receive(case:)`, `.full`/`.off` exhaustivity), field-level diff traces, and coverage enforcement | `Verity`, `VerityCore` |
| **`VerityMacros`** | Optional | `@CaseLenses` (`CaseLens` + `is<Case>` predicates) and `@ObservableState` (per-field SwiftUI `Observation` tracking) | `Verity`, `swift-syntax` |
| **`VerityCore`** | Standalone engine (experimental) | Pure-Swift TLA+ parser, evaluator, BFS/DFS model checker, liveness/fairness checker (`WF`/`SF`), and coverage reports | None |
| **`VerityTranspiler`** | Standalone engine (experimental) | Swift-to-TLA+ transpiler (`struct`, `enum`, `actor`, `choose`/`either`) with automatic `actor` `async`/`await` reentrancy splitting | `VerityCore` |
| **`VerityChecker`** | Standalone engine (experimental) | High-level verification API (`VerityCheck.checkSwift`, `checkTLA`, `transpileSwift`) + `EmbeddedModelChecker` | `VerityCore`, `VerityTranspiler` |
| **`verity`** | CLI (experimental) | Command-line tool (`check`, `transpile`, `--coverage`, `--emit-tla`, `--emit-test`, `--format json`) | `VerityCore`, `VerityTranspiler`, `VerityChecker` |

---

## Complete examples

[`Examples/Apps`](Examples/Apps) holds two full features, each with a `StateMachine`, a SwiftUI screen, a UIKit screen on the same view model, proofs, and runtime tests:

- **Search** — debounce, pagination, pull-to-refresh, and stale responses. Writing it, the proof caught a real bug in the first draft (re-submitting the same query left the screen stuck on "Searching…").
- **Checkout** — authorize, bank challenge, capture, with cancel-and-retry. The proof shows that a cancelled attempt's late authorization can never be charged, and finds the exact trace when the guard is removed.

---

## Using Verity inside a Composable Architecture app

You do not have to adopt Verity's `ViewModel` to use its proofs. [`Adapters/VerityTCA`](Adapters/VerityTCA) hosts a `StateMachine` as a TCA reducer, so an existing TCA app can write one risky feature as a `StateMachine`, prove it, and run it in the store it already has:

```swift
let store = Store(initialState: StateMachineFeature<FeedMachine>.State(FeedMachine())) {
    StateMachineFeature(FeedMachine(), run: { operation in try await api.perform(operation) })
}
store.send(.intent(.refresh))
```

The reducer follows the same dispatch and cancellation rules as `ViewModel`, which are the rules proofs model. A conformance test drives both runtimes with the same random event scripts and requires identical results after every event. The adapter is a separate package, so the core package keeps no third-party runtime dependencies. See its [README](Adapters/VerityTCA/README.md).

---

## Installation

Verity is pre-1.0: the API can change between minor versions (`0.1` to `0.2`), and patch versions only fix bugs. `from: "0.1.0"` therefore stays on `0.1.x`.

Add `Verity` to your `Package.swift` (or via Xcode → **Add Package Dependencies**):

```swift
dependencies: [
    .package(url: "https://github.com/min/verity.git", from: "0.1.0"),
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
# Run all test suites (strict Swift 6)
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

---

## License

Verity is available under the MIT License. See [LICENSE](LICENSE).
