# Writing Formal Proofs (`VouchTesting`)

Import `VouchTesting` in your test target and call `.verify { ... }` on any `StateMachine`.

<p align="center">
  <img alt="Unit Tests vs. Vouch Formal Proofs" src="../assets/vouch-verification-flow.png" width="600">
</p>

## Zero-`$0` Fluent Proof DSL

Vouch provides a natural-English, `KeyPath`-driven proof DSL (`StatePredicate`) so formal proofs read cleanly without `$0` closures or nested callback boilerplate:

```swift
import Testing
import VouchTesting

@Test func verifyDashboard() {
    let result = DashboardMachine().verify {
        // 1. Declared intents to explore (with preconditions & per-path budgets)
        allow(.refresh)
            .unless(\.phase == .loading)
            .upTo(2)

        allow(each: DashboardMachine.Filter.self, via: DashboardMachine.Intent.selectFilter)
            .upTo(2)

        // 2. Safety & transition invariants (checked on EVERY reachable state / step)
        whenever(!\.isFiltering && \.displayedFilter != nil)
            .mustHold("settled filter matches selection", \.displayedFilter == \.filter)

        whenever(\.phase == .failed)
            .mustNotHold("no filter shown during failure", \.displayedFilter != nil)

        neverDecreases("generation is monotonic", \.generation)

        // 3. Liveness properties (must eventually happen under weak fairness)
        whenever(\.phase == .loading)
            .mustEventually("loading settles", \.phase != .loading)

        eventuallyFinishes("filtering settles", \.isFiltering)

        // 4. Anti-vacuity checks & background cancel-race stress testing
        mustReach("loaded", \.phase == .loaded)
        mustReach("failed", \.phase == .failed)
        simulateCancelRaces()
        requireFullCoverage()
    }

    #expect(result.passed, "\(result.report)")
}
```

## KeyPath Predicate Operators (`StatePredicate`)

Any boolean or comparison expression over `State` KeyPaths builds a `Sendable` `StatePredicate<State>` automatically:

- **Equality & ordering against values:** `\.phase == .loading`, `\.displayedFilter != nil`, `\.displayedFilter == .active`, `\.retryCount <= 3`, `\.generation >= 0`
- **Comparing two fields directly:** `\.displayedFilter == \.filter` (including `Optional` vs. non-optional KeyPaths), `\.completedCount <= \.totalCount`
- **Boolean composition:** `!\.isFiltering`, `!\.isFiltering && \.displayedFilter != nil`, `\.phase == .loaded || \.phase == .failed`
- **Optional labels:** Every rule accepts either an explicit label (`always("bounded", \.count <= 10)`) or omits it (`always(\.count <= 10)`, which auto-labels with the expression and `file:line`).
- **Escape hatch:** When complex logic doesn't fit a KeyPath expression, every rule also accepts a named closure (`{ state in ... }`).

## DSL Reference

### Declaring Intents
| Primitive | Purpose |
|---|---|
| `allow(.refresh)` | Declare a single `Intent` |
| `allow(anyOf: .a, .b)` | Declare multiple `Intent`s sharing preconditions & budget |
| `allow(each: Filter.self, via: Intent.selectFilter)` | Auto-expand every case of a `CaseIterable` enum |
| `allowIntents { state in ... }` | Compute dynamic `Intent`s from the current state |
| `.when(...)` / `.unless(...)` / `.upTo(n)` | Chainable preconditions and per-path invocation budgets |
| `onWork { work in ... }` | Override `StateMachine.outcomes(of:)` inside a proof |
| `sliceWork { op in ... }` / `sliceTerminalWork { ... }` | Partially override outcomes for selected work (return `nil` to keep defaults); composable |
| `ignoreWork(.poll)` / `ignoreWork(where:)` | Silence orthogonal work items (both emissions and terminal outcomes) in a focused proof slice |

A proof that uses `sliceWork`, `sliceTerminalWork`, or `ignoreWork` no longer explores every completion the machine declares. It can still pass, but `result.isExhaustive` is `false`, `result.boundsHit` contains `.workOutcomesSliced`, and the report carries a `NOTE` saying it proves the slice only. Cover the left-out work in another proof.

### Safety, Transition, Liveness & Anti-Vacuity Rules
| Primitive | Kind | Meaning |
|---|---|---|
| `always(...)` | Safety (`[]P`) | Must hold in every reachable state |
| `never(...)` | Safety (`[]~P`) | Must never hold in any reachable state |
| `whenever(P).mustHold(Q)` | Safety (`[](P => Q)`) | Whenever `P` holds, `Q` must also hold |
| `whenever(P).mustNotHold(Q)` | Safety (`[](P => ~Q)`) | Whenever `P` holds, `Q` must never hold |
| `neverDecreases(\.field)` / `neverIncreases(\.field)` | Transition | Monotonicity checked on every `(before, event, after)` edge |
| `onEveryTransition { before, event, after in ... }` | Transition | Custom two-state edge invariant |
| `whenever(P).mustEventually(Q)` | Liveness (`P ~> Q`) | Whenever `P` holds, fair execution eventually reaches `Q` |
| `eventuallyFinishes(...)` | Liveness (`P ~> ~P`) | Whenever an in-progress condition holds, it eventually clears |
| `eventually(...)` / `alwaysEventually(...)` | Liveness (`<>P` / `[]<>P`) | Eventually holds / holds infinitely often |
| `mustReach(...)` | Anti-vacuity | Fails the proof if no reachable state satisfies the predicate |

### Composing Proofs & Options
- **`ProofGroup<Machine> { ... }`**: Extract shared safety invariants or action sets and drop them directly into multiple `machine.verify { ... }` blocks.
- **Composable modifiers**: `simulateCancelRaces()`, `simulateSilentCancellation()`, `ignoreExternalCancellations()` / `exploreExternalCancellations(_:)`, `requireFullCoverage()`, `maxStates(n)`, `maxDepth(n)`, `maxInFlightWork(n)`, `maxStreamEmissions(n)`, `allowBoundedExploration()`, `checkDeadlock()`, `checkLiveness()`, `searchStrategy(.bfs / .dfs)`.
- **Classic UpperCamelCase aliases**: `Action`, `Always`, `Never`, `Eventually`, `LeadsTo`, `AlwaysEventually`, `UserIntents`, `OnWork`, and `Options` remain fully supported for backwards compatibility.

## Reading Counterexamples & Coverage Reports

- **`result.report`**: Prints the step-by-step trace (the shortest one under the default BFS; DFS traces are valid but not minimal) using `Mirror` field-level diffs (`* phase: idle -> loading`) while omitting `@ProofIgnored` fields. If `maxStates` is hit, automatically appends a **State-Space Field Cardinality** advisory highlighting which fields drove state growth (`result.stateSpaceDiagnostics`).
- **`result.swiftTestSnippet`**: Generates a `@Test` skeleton that replays the counterexample's `reduce` calls. It contains no assertion (add the one that matters to you) and assumes your machine has a no-argument initializer.
- **Liveness counterexamples** show the path into the offending loop followed by the loop itself.
- **`result.coverage` / `result.coverageReport`**: Lists hit counts for every declared `Intent`, `Work` outcome, and external cancellation, flagging unreachable `0`-hit actions (`<-- UNREACHABLE (0 hits)`). Add `requireFullCoverage()` inside `.verify { ... }` to fail the proof automatically if any declared intent is dead. An intent counts as covered only if firing it changed the state or the in-flight work at least once; an `allowIntents { ... }` rule that never produces such an intent also fails.

## Cancel-Race Verification (`simulateCancelRaces()`)

On real background threads, a task can finish and queue its result right as `cancel()` fires on `@MainActor`. Enabling `simulateCancelRaces()` explores both clean cancellation and the late-delivery race, proving your reducer guards state defensively rather than relying solely on task cancellation.

## Scripted Scenario Testing (`TestDriver`)

To complement exhaustive `.verify { ... }` proofs with step-by-step integration tests, use `TestDriver` (supports both `.full` strict mode and `.off` non-exhaustive mode, recursive nested field diffs on failure, `ServiceValues` propagation, `ExecutableStateMachine` zero-closure init, and `CaseLens` matching via `receive(case:)`):

```swift
let driver = TestDriver(ProfileMachine(), clock: TestClock()) { op in
    // mock async work
}
try await driver.send(.load) { state in
    state.isLoading = true
}
let loadedName = try await driver.receive(case: ProfileMachine.Intent.loadedLens) { state in
    state.isLoading = false
    state.name = "Min"
}
try await driver.finish() // fails if unasserted intents or leaked tasks remain
```

## How a Proof Is Generated

A proof calls your machine's own `reduce` on every state the feature can reach. Nothing is translated or generated.

**Snapshots.** Each node of the search graph is keyed by a snapshot key: `machine.proofKey(for: state)` (which defaults to `state` itself when `State: Hashable`), the bag of in-flight work (a multiset, so two identical requests in flight are two entries, each remembering the intent that started it), and how much of each `.upTo` budget has been used. Two snapshots with equal keys are the same node. `reduce` and invariants run on the full `State` of every generated successor; liveness, `mustReach`, and further exploration use the first `State` seen for each key.

**Steps.** From each snapshot, Vouch generates every possible next step:

| Step | When it is possible | What Vouch does |
|---|---|---|
| User intent | An `allow(...)` rule's `.when` / `.unless` holds and its `.upTo` budget remains | Calls `reduce`, adds the returned work to the bag, removes work that `shouldCancel` or a cancel group supersedes |
| Work completes | For each in-flight item and each outcome it declares | Removes one instance of the item and calls `reduce` with that outcome |
| Fire-and-forget work finishes | For each in-flight non-stream item that declares no outcomes | Removes it; state is unchanged |
| Stream emits | For each in-flight stream, up to `maxStreamEmissions` | Calls `reduce` with the emission; the stream stays in flight |
| Intent cancelled | The machine declares a `cancellationIntent` for an in-flight origin | Drops all the work of one dispatch (`handle.cancel()`), of every dispatch of that intent (`cancel(intent)`), or of several intents at once (`cancel(where:)`), then dispatches the cancellation intent of each, in every order |
| Cancel race | `simulateCancelRaces()` | As above, but any of the cancelled work can also deliver one late result |
| Silent cancel | `simulateSilentCancellation()` | Drops work with no intent dispatched, as `handle.cancel()` (without `cancellationIntent`) or `cancelAllWork()` does |

**Checks.** State invariants are evaluated on every generated state and transition invariants on every edge, before deduplication. Once the graph is complete, liveness rules are checked by looking for dead ends and cycles that never satisfy the property.

**Fairness.** A cycle is only a liveness counterexample if it is fair. Non-streaming work and finite stream terminal outcomes that stay in flight around the whole cycle without completing or being cancelled are assumed to complete eventually, so such a cycle is dismissed; work that is cancelled and replaced around the cycle (for example via `cancelsPrevious`) is not starved and remains a real livelock. Unbounded streams and mid-stream emissions carry no fairness assumption: an unbounded stream may stay silent forever, so a liveness rule that needs it to emit fails.

**Keeping the state space finite.** An intent that spawns work and can fire without limit makes the bag grow forever. Give such intents a guard (`.unless(\.isLoading)`) or a budget (`.upTo(n)`). The same goes for counters and for `NavigationPathState`, whose element IDs are never reused: bound `.push`.

## Bounds and Exhaustiveness

`result.passed` is `true` only when the whole declared model was explored.

| Bound | Default | If it is hit |
|---|---|---|
| `maxStates(n)` | 100,000 | Run fails as not exhaustive; liveness not checked |
| `maxDepth(n)` | none | Same. Every rule except liveness still checks the states at the limit |
| `maxInFlightWork(n)` | 8 | Same (a transition had to be discarded) |
| `maxStreamEmissions(n)` | 2 for each running stream | Noted in the report; does not fail the run |

`result.isExhaustive`, `result.boundsHit`, `result.truncatingBounds`, and `result.livenessChecked` say what happened. To accept a bounded check deliberately, add `allowBoundedExploration()`: the run can then pass, and its report is headed `PASS (BOUNDED CHECK - NOT A PROOF)`. When `maxStates` is hit the report includes a field-cardinality advisory showing which fields drove the growth.

## `ProofKey`, `@ProofIgnored`, and What Projection Costs

Both custom `ProofKey` projections (`func proofKey(for state: State) -> ProofKey`) and `@ProofIgnored` fields narrow state identity so large or unbounded payloads don't multiply the state space.

- **Prefer `ProofKey` for data-heavy features** where `State` holds non-`Hashable` models or fields whose presence/emptiness drives reducer control flow (`!state.messages.isEmpty`, `!state.draft.isEmpty`, `state.working != nil`). `State` only needs `Equatable & Sendable`, the reducer reads real production fields directly without shadow booleans, and `ViewModel` keeps full per-field `Equatable` observation tracking.
- **Use `@ProofIgnored` for small opaque fields** on a `Hashable` `State` (e.g. timestamps or debug metadata) or for payload-carrying `Intent` associated values (`case loaded(items: ProofIgnored<[Item]> = [])`).
- **Soundness rule:** Invariants are evaluated on every generated successor before deduplication, so an invariant reading unprojected fields is checked on each one. However, if two states share the same `ProofKey`, only the first is explored further — so include every predicate the reducer branches on in `ProofKey` (and never mark a field `@ProofIgnored` if the reducer branches on it). `mustReach` predicates are evaluated on that first state too, so they should read only what the key holds.
- **What the proof itself asks is checked.** If two states share a key, but an `allow` rule gives other intents in one than in the other, or the condition of a liveness rule has another answer, the proof fails and says which rule it is. Add what the rule reads to the key.
- **The report tells you when a key merged states.** `result.projectedStatesMerged` counts generated states that shared a key with an already-explored state while differing as a full `State`, and a passing report carries a `NOTE` with that count. A non-zero count is expected for a data-heavy feature; it is the reminder that the pass depends on the key being faithful. The verifier cannot see what the reducer branches on, so it cannot check that part for you.

## Xcode Hosted Unit Tests (`TEST_HOST`)

`TestDriver` ships inside `Vouch` itself so scenario tests do not need to link `VouchTesting`. When running `.verify { ... }` proofs inside an Xcode app's hosted unit test bundle (`TEST_HOST`):

- **Best option:** put formal proofs in a SwiftPM `.testTarget` (or a non-hosted unit test target). Proofs are pure Swift and run in milliseconds without booting a simulator.
- **If proofs live in a hosted unit test bundle:** link `VouchTesting` on the app target rather than separately on the test bundle (do **not** link `Vouch` in the app and `VouchTesting` in the test bundle, or Xcode will embed two copies of `Vouch` across the host and test binaries). With dead-code stripping enabled (`-dead_strip`), unreferenced `VouchTesting` / `VouchCore` symbols are stripped from Release builds.

## Work without declared outcomes

`AsyncWork` normally declares every intent it can deliver, which is what lets a proof explore each completion and lets the runtime report a handler that delivers anything else. Three kinds opt out:

| Kind | Delivers | In a proof |
|---|---|---|
| `.fireAndForget(op)` | Nothing | Modelled exactly: the work runs, can be cancelled or supersede its cancel group, and finishes with no intent |
| `.dynamic(op)` | Whatever `execute:` / `onBranch:` returns | Fails verification unless the proof supplies outcomes with `sliceWork`, `ignoreWork` or `onWork` |
| `.dynamicStream(op)` | Whatever the stream sends | Same as `.dynamic` |

When a proof supplies outcomes for dynamic work, the result carries `.dynamicWorkOutcomesAssumed` in `boundsHit`, `isExhaustive` is `false`, and the report says so. The runtime cannot check dynamic work against anything, so such a pass covers only the outcomes the proof assumed. Prefer declared outcomes for anything a proof is meant to cover.

`.dynamic` work needs something that can return an intent: the `execute:` initializer or an `onBranch:` handler. Run with only a `run:` handler it delivers nothing, and the runtime reports an issue.
