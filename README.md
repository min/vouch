<div align="center">

<img alt="Vouch" src="assets/vouch-icon.png" width="144" height="144">

<h1>Vouch</h1>

<p>
  <strong>Formal verification for Swift state machines in <code>swift test</code></strong>
</p>

<p>
  <img src="https://img.shields.io/badge/Swift-6.0-F05138?style=flat-square&logo=swift&logoColor=white" alt="Swift 6.0">
  <img src="https://img.shields.io/badge/Platforms-iOS%2017+%20%7C%20macOS%2014+%20%7C%20tvOS%2017+%20%7C%20watchOS%2010+%20%7C%20visionOS%201+-0F172A?style=flat-square" alt="Platforms: iOS 17+, macOS 14+, tvOS 17+, watchOS 10+, visionOS 1+">
  <img src="https://img.shields.io/badge/Core%20targets-zero%20dependencies-34D399?style=flat-square" alt="Core targets have zero dependencies">
  <img src="https://img.shields.io/badge/License-MIT-0F172A?style=flat-square" alt="MIT License">
</p>

<p>
  <a href="#installation">Installation</a> ·
  <a href="#walkthrough">Walkthrough</a> ·
  <a href="#how-a-proof-is-generated-from-your-code">How proofs work</a> ·
  <a href="#what-a-pass-means-and-what-it-does-not">Proof scope</a> ·
  <a href="#modules">Modules</a> ·
  <a href="#examples-and-integrations">Examples</a> ·
  <a href="#standalone-cli">CLI</a> ·
  <a href="#documentation">Docs</a>
</p>

</div>

**Vouch** is a Swift 6 state-machine library with a built-in model checker that runs inside `swift test`. You write your feature logic once (state, inputs, and async outputs), run it live in SwiftUI or UIKit through an `Observable` `ViewModel`, and exhaustively verify every reachable ordering of declared inputs and async outputs (with opt-in checks for cancellations and late-reply races). When a race or stuck state is possible (such as a feed stuck in `.loading` after a cancel), Vouch returns a step-by-step counterexample (and the shortest path for safety violations) so your test fails with the exact trace.

Unlike external model checkers such as TLA+/TLC, there is no separate specification language, no JVM toolchain, and no third-party runtime dependency. Because each async task declares its possible outcomes right in Swift and each proof lists which external inputs can fire, Vouch explores every reachable combination directly on your `reduce` function with breadth-first search, tracking both state and in-flight work until no new states remain. You can write and prove the state machine before building any UI or networking code, and because the proof runs against the same `reduce` function your app ships, the state-machine logic and what you verify cannot drift apart.

<p align="center">
  <img alt="The same feature logic drives state updates and async work in the app and supplies the transitions checked in tests." src="assets/vouch-architecture.png" width="600">
</p>

- **In your app:** `ViewModel` processes each input on `@MainActor`, runs the returned async work off the main actor by default, cancels stale tasks when you declare `shouldCancel` or a cancel group, and feeds outputs back in order while SwiftUI and UIKit observe the state.
- **In `swift test`:** `VouchTesting` runs the same transition function across every reachable combination of declared inputs and async outputs (plus opt-in cancellation and late-reply checks), without making real network calls or driving the UI.

## Installation

Vouch 0.3.1 uses Swift 6.0 and supports iOS 17, macOS 14, tvOS 17, watchOS 10, visionOS 1, and later versions.

Add `https://github.com/min/vouch.git` in Xcode or use these entries in `Package.swift`. The package is pre-1.0, so the example limits updates to the 0.3.x series.

```swift
dependencies: [
    .package(url: "https://github.com/min/vouch.git", .upToNextMinor(from: "0.3.1")),
],
targets: [
    .target(
        name: "MyApp",
        dependencies: [.product(name: "Vouch", package: "vouch")]
    ),
    .testTarget(
        name: "MyAppTests",
        dependencies: [
            "MyApp",
            .product(name: "VouchTesting", package: "vouch"),
        ]
    ),
]
```

`Vouch` and `VouchTesting` have no third-party dependencies. SwiftPM still resolves `swift-syntax` when you add the package because it powers the compiler plugin for the optional `VouchMacros` product.

> **Migrating from Verity 0.2.0:** `0.3.0` is the first release under the `Vouch` name (`Verity` → `Vouch`, `VerityTesting` → `VouchTesting`, `VerityMacros` → `VouchMacros`, `VerityTCA` → `VouchTCA`, and `verity` CLI → `vouch`).

## Walkthrough

### Describe a refresh

In a `StateMachine`, inputs are modelled as an `Intent` enum, async outputs are `AsyncWork` values, and `reduce(_:intent:)` is the transition function that updates `State` and returns any work to start. In this feed example, a `.refresh` input starts one `"fetch"` operation and declares both possible completion outcomes (`.loaded` and `.failed`) alongside it.

```swift
import Vouch

struct FeedMachine: StateMachine {
    enum Phase: Hashable, Sendable {
        case idle, loading, loaded, failed
    }

    struct State: Hashable, Sendable {
        var phase = Phase.idle
    }

    enum Intent: Hashable, Sendable {
        case refresh, loaded, failed
    }

    typealias Work = AsyncWork<String, Intent>
    let initialState = State()

    func reduce(_ state: inout State, intent: Intent) -> [Work] {
        switch intent {
        case .refresh:
            state.phase = .loading
            return [.throwing("fetch", onSuccess: .loaded, onFailure: .failed)]
        case .loaded:
            state.phase = .loaded
            return []
        case .failed:
            state.phase = .failed
            return []
        }
    }
}
```

### Run the request in the app

Supply the fetch function when you create the view model. Since the machine has only one operation, the handler can ignore its name.

```swift
@MainActor
func makeFeedViewModel(
    fetch: @escaping @Sendable () async throws -> Void
) -> ViewModel<FeedMachine> {
    ViewModel(FeedMachine(), run: { _ in try await fetch() })
}
```

Calling `viewModel.send(.refresh)` sets the phase to `.loading` before the request runs. For this `.throwing` work item, a normal return delivers `.loaded` and an error delivers `.failed`.

### Check that loading ends

Allow at most one refresh per path. Assuming the fetch eventually finishes, the machine must always leave `.loading`. That liveness rule alone would pass even if the machine always succeeded. The two `mustReach` rules check that both success and failure are reachable.

```swift
import Testing
import VouchTesting
@testable import MyApp

@Test func refreshSettles() {
    let result = FeedMachine().verify {
        allow(.refresh).unless(\.phase == .loading).upTo(1)
        whenever(\.phase == .loading).mustEventually("loading settles", \.phase != .loading)
        mustReach("loaded", \.phase == .loaded)
        mustReach("failed", \.phase == .failed)
        requireFullCoverage()
    }
    #expect(result.passed, "\(result.report)")
    #expect(result.isExhaustive)
    #expect(result.statistics.distinctStates == 4)
    #expect(result.statistics.transitionsExplored == 3)
}
```

Only `.refresh` is an external intent. The fetch supplies the other two intents. The first transition uses the entire refresh budget, so the graph ends at `.loaded` or `.failed`.

```text
(idle, no work)
  └─ .refresh → (loading, fetch in flight)
                   ├─ .loaded → (loaded, no work)
                   └─ .failed → (failed, no work)
```

[ReadmeExampleTests.swift](Tests/VouchTests/ReadmeExampleTests.swift) checks these four snapshots and three transitions. Run it from the repository root with `swift test --filter ReadmeExampleTests`.

### What if the request is cancelled?

`FeedMachine` uses the default `cancellationIntent(for:)`, which returns `nil`. If the app calls `viewModel.cancel(.refresh)` while the fetch is in flight, the work disappears without sending an intent. The proof above excludes that case.

Add `simulateSilentCancellation()` inside the same `verify` block. The `loading settles` rule now fails. Here is the counterexample from `result.report`.

```text
Counterexample trace (3 states):
  State 1: <Init>
     phase = idle
  State 2: <user: refresh>
   * phase: idle -> loading
   * inFlight = [fetch]
  State 3: <cancel(refresh) [no cancellationIntent]>  <-- cycle starts here
     (state unchanged)
   * inFlight = []
  --> loops back to State 3
```

The last state can persist forever. Nothing remains to deliver `.loaded` or `.failed`. To handle `cancel(.refresh)`, add a `.cancelled` intent, return it from `cancellationIntent(for:)` for `.refresh`, and reset the phase to `.idle` in the reducer. Because `cancelAllWork()` still drops work silently without sending an intent, leaving `simulateSilentCancellation()` enabled will still fail the proof through `cancelAllWork()`; once `cancellationIntent(for:)` is defined, the default proof explores `cancel(.refresh)` automatically without `simulateSilentCancellation()`.

## How a proof is generated from your code

A scripted test chooses one sequence of events. A proof describes which steps are possible and which properties should hold across the resulting graph. For a `StateMachine`, the verifier calls your Swift reducer directly. No separate specification or translation to TLA+ is required.

<p align="center">
  <img alt="A scripted test follows one refresh to success. A proof can also explore declared intents, late responses and cancellations, and show the path to a violation." src="assets/vouch-verification-flow.png" width="600">
</p>

Each node is a **snapshot**. Its key combines the state's `ProofKey`, the work in flight (including duplicate requests and their originating intents), the amount of each `.upTo` budget used, and how many times each running stream has emitted. This is why `.loading` with a pending fetch and `.loading` after cancellation are different nodes.

From each snapshot, the verifier considers every enabled step.

- **External intents.** An `allow` rule can fire when its guard holds and its budget permits. For each intent it dispatches, the verifier calls `reduce`, removes work cancelled by `shouldCancel` or a cancel group, and adds the returned work.
- **Work outcomes.** Any pending request can finish next. The verifier tries each declared outcome in turn. A stream can emit repeatedly and stays in flight until cancellation or a terminal outcome. A `.fireAndForget` item finishes without sending an intent.
- **Cancellation.** By default, the verifier explores external cancellation when `cancellationIntent(for:)` returns an intent. `simulateCancelRaces()` also allows a result from any of the cancelled tasks to arrive once after cancellation; `ViewModel` and `VouchTCA` already drop results from cancelled tasks at runtime, so this mode is a defensive over-approximation that checks whether your reducer handles late replies on its own. `simulateSilentCancellation()` covers `cancelAllWork()` and calls to `cancel(_:)` for which the machine returns no cancellation intent.

**Safety** rules such as `always` and `never` check the initial state and every generated successor. Transition rules such as `neverDecreases` and `onEveryTransition` check each edge. These checks run before the verifier merges equivalent snapshots. The default breadth-first search finds a shortest path to a safety violation.

**Liveness** rules such as `mustEventually` check the completed graph for states where progress can stop and cycles where the required condition never holds. The checker assumes that each request and each finite stream eventually finishes, unless it is cancelled. This is called *weak fairness*. It makes no such assumption about external intents, cancellations, or stream emissions.

**Reachability and coverage** guard against passing a check because the relevant path was never exercised. `mustReach` requires a matching state somewhere in the graph. `requireFullCoverage()` requires each declared external intent to change state or in-flight work at least once.

## What a pass means, and what it does not

For an exhaustive check, assert both `result.passed` and `result.isExhaustive`. Together they mean the verifier explored the declared model without hitting exploration bounds and found no reachable violation of the safety rules or fair execution that breaks a liveness rule (soundness of any custom `ProofKey` or `@ProofIgnored` projection still rests on you, as noted below).

The scope comes from your inputs. The feed proof covers one refresh with two possible outcomes. Its `.unless` guard and `.upTo(1)` budget constrain the proof only. The app can still send a second refresh.

### Reading the result

On failure, read `result.report` for the reason and any counterexample. For a regression test, start with `result.swiftTestSnippet` and add your own assertion. If a run passes with `isExhaustive == false`, check `result.boundsHit` for the reason.

| What limited the search | How to interpret the result |
|---|---|
| `maxStates`, `maxDepth`, or `maxInFlightWork` cut off exploration | The run fails by default and skips liveness checks (defaults: `maxStates = 100,000`, `maxInFlightWork = 8`). With `allowBoundedExploration()`, it can return `PASS (BOUNDED CHECK - NOT A PROOF)`. |
| A stream reached `maxStreamEmissions` | The default is two emissions per stream. The report flags the limit. Finite streams can still finish after reaching it. |
| `sliceWork`, `sliceTerminalWork`, `onWork` (omitting declared outcomes), `ignoreWork`, or excluded external cancellations | The result covers only the slice. `ignoreExternalCancellations()` is flagged when it actually removes a possible cancellation. |
| `.dynamic` or `.dynamicStream` work | These declare no outcomes. Supply the possibilities with `onWork` or `sliceWork`, or exclude the work with `ignoreWork`. Otherwise verification fails. The result records `.dynamicWorkOutcomesAssumed` in `boundsHit`. |

### Choosing what counts as the same state

When `State` is `Hashable`, the default `ProofKey` is the state itself. For large payloads, implement `proofKey(for:)` to project an `Equatable & Sendable` state onto a smaller, hashable key. For a display-only field, `@ProofIgnored` excludes its value from synthesized equality and hashing.

The verifier checks invariants and `mustReach` on each generated state, but only the first state for a given snapshot key drives further exploration and liveness. The key must preserve every distinction that affects those checks or the reducer's decisions. Step rules are also checked on the steps out of a state that was merged, but not on what follows those steps. Never branch on an ignored field.

`result.projectedStatesMerged` counts generated states (on passing runs) that differed from the state already stored under the same custom `ProofKey` or `@ProofIgnored` projection. The verifier cannot tell whether the projection is sound.

### Checking the runtime

A proof does not run network calls, check UI wiring, or establish that a service fulfills its contract. `ViewModel` reports detectable contract violations through `\.runtimeIssue`, including an `execute:` handler returning an undeclared outcome. Dynamic work has no declared outcomes to validate against. Use `TestDriver` or live view model tests to exercise the handlers.

The repository also [checks a hand-written model of `ViewModel`](Tests/VouchTests/ViewModelFormalProofTests.swift) for dispatch, cancellation, and task cleanup. Those safety results apply to the model. Separate tests exercise the implementation.

## Modules

The [package manifest](Package.swift) defines seven products. Most apps use `Vouch` in the app target and `VouchTesting` in the test target.

| Product | Purpose | Dependencies |
|---|---|---|
| `Vouch` | Define features with `StateMachine`, `ExecutableStateMachine`, `ComposedStateMachine`, or `DelegatingStateMachine`. Run them with `ViewModel` or script scenarios with `TestDriver`. Includes `AsyncWork`, `ProofKey`, and `@ProofIgnored`. | None |
| `VouchTesting` | Write proofs with `verify`, key-path predicates, and `ProofGroup`. Inspect counterexamples, coverage, and state-space diagnostics. | `Vouch`, `VouchCore` |
| `VouchMacros` (optional) | Generate case lenses, observation support, and state projections with `@CaseLenses`, `@ObservableState`, and `@ProofKey` (`@ProofProjected`, `@ProofExcluded`). | `Vouch`, `swift-syntax` via the plugin |
| `VouchCore` | Parse, evaluate, and check a subset of TLA+. | None |
| `VouchTranspiler` | Translate a subset of Swift, including actor specifications, into TLA+. | `VouchCore` |
| `VouchChecker` | Run standalone checks from Swift with `VouchCheck` and `EmbeddedModelChecker`. | `VouchCore`, `VouchTranspiler` |
| `vouch` | Check specifications and inspect generated TLA+ from the command line. | `VouchCore`, `VouchTranspiler`, `VouchChecker` |

In `Vouch`, `AsyncWork` supports declared outcomes through `.run`, `.throwing`, `.branching`, `.stream`, and `.debounced`. Use `.fireAndForget` when the work sends no intent. Use `.dynamic` or `.dynamicStream` when the handler can deliver intents you cannot enumerate in advance.

For one-time signals such as dismissal, `DelegatingStateMachine` lets `reduce(_:intent:events:)` emit synchronous events. `ViewModel` delivers them to `onDelegate:` in order after committing state. The default two-argument reducer used by proofs discards those events. Assert them separately with `TestDriver.expectDelegates(_:)`.

## Examples and integrations

[Examples/Apps](Examples/Apps) contains two features with SwiftUI and UIKit screens, proofs, and runtime tests with fake services. The [demo app](Examples/Apps/Demo) also includes UI tests (not run in CI).

- [Search](Examples/Apps/Tests/VouchExamplesTests/SearchProofTests.swift) combines debouncing, pagination, and refresh. With the stale-response guard disabled, `simulateCancelRaces()` shows how a late reply can replace the results for a newer query (a defensive reducer check, since `ViewModel` itself drops cancelled task results).
- [Checkout](Examples/Apps/Tests/VouchExamplesTests/CheckoutProofTests.swift) models authorization, a bank challenge, and capture. With the attempt check disabled, `simulateCancelRaces()` catches a cancelled payment's authorization arriving during the next attempt.

### Proof size and timing

Measured with `swift test` (Debug build, Apple Silicon) on the checked-in proofs:

| Proof | Interleaved inputs and work | Distinct states | Transitions | Time |
|---|---|---:|---:|---:|
| [Feed](Tests/VouchTests/ReadmeExampleTests.swift) | 1 refresh, 1 fetch (success or failure) | 4 | 3 | < 1 ms |
| [Checkout](Examples/Apps/Tests/VouchExamplesTests/CheckoutProofTests.swift) | 2 pay taps, bank challenge/abandon, capture retry, cancel races | 328 | 1,332 | ~34 ms |
| [Dashboard](Tests/VouchTests/DashboardHydrationTests.swift) | 3 parallel sources, partial failure/retry, background filter, cancel races | 9,162 | 40,884 | ~1.2 s |
| [Search](Examples/Apps/Tests/VouchExamplesTests/SearchProofTests.swift) | 3 query edits, debounce, 2 pages, refresh, retry, cancel races | 14,650 | 114,490 | ~4.5 s |

Because Vouch deduplicates snapshots (state, in-flight work, and counters) into a graph, two different histories that reach the same snapshot are merged and only explored once from there. A graph of 14,650 states and 114,490 transitions covers millions of distinct event orderings. By default, exploration is capped at `maxStates = 100,000` and `maxInFlightWork = 8` (both configurable) and fails if a cap is hit rather than silently passing a partial check.

### The Composable Architecture

The separate [VouchTCA package](Adapters/VouchTCA) hosts a Vouch machine as a `StateMachineFeature` reducer in an existing store. Proofs still target the Vouch machine. The adapter cannot verify arbitrary TCA reducers.

The adapter's [conformance tests](Adapters/VouchTCA/Tests/VouchTCATests/ConformanceTests.swift) compare state and in-flight work across the store, `ViewModel`, and a reference model after each event. See the [adapter setup](Adapters/VouchTCA/README.md) for installation by local path.

## Standalone CLI

The standalone TLA+ engine and Swift actor transpiler are **experimental**. The CLI accepts `.tla` files with a companion `.cfg` or a [documented subset of Swift](docs/CLIAndTLA.md#supported-swift-subset). For actors, the transpiler splits methods at supported statement-level `await` points so the checker can explore interleavings of concurrent callers. Unsupported constructs produce errors.

Run these commands from the repository root. The first actor allows two concurrent refreshes. The fixed version sets `isRefreshing` before suspending.

```bash
# Expect a counterexample, then a pass.
swift run vouch Examples/TokenRefreshActor.swift
swift run vouch Examples/TokenRefreshActorFixed.swift

# Inspect the generated TLA+ and configuration.
swift run vouch transpile Examples/TokenRefreshActor.swift

# Check a TLA+ specification and show action coverage.
swift run vouch Examples/Mutex.tla --coverage
```

A violation exits with code 1, usage or parse/evaluation errors exit with code 2, and if `--max-states` (default 200,000) or `--max-depth` cuts the search short, the CLI reports `INCOMPLETE` and exits with code 3.

CI runs the reference TLC model checker on a [conformance corpus](Tests/TLCConformance) of hand-written and transpiled specifications. [The comparison](docs/CLIAndTLA.md#conformance-with-tlc) establishes agreement on the supported cases in that corpus. It does not establish general TLA+ equivalence.

## Documentation

- [Architecture](docs/Architecture.md) covers work scheduling, state projection, composition, services, and delegates.
- [Writing proofs](docs/WritingProofs.md) covers the proof DSL, cancellation, bounds, coverage, and reading counterexamples.
- [SwiftUI and UIKit](docs/UIKitAndSwiftUI.md) covers observation, bindings, navigation, and scoped view models.
- [CLI, Swift actors, and TLA+](docs/CLIAndTLA.md) lists supported language constructs, CLI options, and exit codes.

## License

Vouch is available under the [MIT License](LICENSE).
