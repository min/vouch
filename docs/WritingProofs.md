# Writing Formal Proofs (`VerityTesting`)

Import `VerityTesting` in your test target and call `.verify { ... }` on any `StateMachine`.

<p align="center">
  <img alt="Unit Tests vs. Verity Formal Proofs" src="../assets/verity-verification-flow.png" width="600">
</p>

## Zero-`$0` Fluent Proof DSL

Verity provides a natural-English, `KeyPath`-driven proof DSL (`StatePredicate`) so formal proofs read cleanly without `$0` closures or nested callback boilerplate:

```swift
import Testing
import VerityTesting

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
- **Composable modifiers**: `simulateCancelRaces()`, `requireFullCoverage()`, `maxStates(n)`, `maxDepth(n)`, `maxInFlightWork(n)`, `checkDeadlock()`, `checkLiveness()`, `searchStrategy(.bfs / .dfs)`.
- **Classic UpperCamelCase aliases**: `Action`, `Always`, `Never`, `Eventually`, `LeadsTo`, `AlwaysEventually`, `UserIntents`, `OnWork`, and `Options` remain fully supported for backwards compatibility.

## Reading Counterexamples & Coverage Reports

- **`result.report`**: Prints the minimal step-by-step trace using `Mirror` field-level diffs (`* phase: idle -> loading`) while omitting `@ProofIgnored` fields. If `maxStates` is hit, automatically appends a **State-Space Field Cardinality** advisory highlighting which fields drove state growth (`result.stateSpaceDiagnostics`).
- **`result.swiftTestSnippet`**: Generates a deterministic `@Test` regression skeleton reproducing the exact counterexample.
- **`result.coverage` / `result.coverageReport`**: Lists hit counts for every declared `Intent`, `Work` outcome, and external cancellation, flagging unreachable `0`-hit actions (`<-- UNREACHABLE (0 hits)`). Add `requireFullCoverage()` inside `.verify { ... }` to fail the proof automatically if any declared intent is dead.

## Cancel-Race Verification (`simulateCancelRaces()`)

On real background threads, a task can finish and queue its result right as `cancel()` fires on `@MainActor`. Enabling `simulateCancelRaces()` explores both clean cancellation and the late-delivery race, proving your reducer guards state defensively rather than relying solely on task cancellation.

## Scripted Scenario Testing (`TestDriver`)

To complement exhaustive `.verify { ... }` proofs with step-by-step integration tests, use `TestDriver` (supports both `.full` strict mode and `.off` non-exhaustive mode, plus `CaseLens` matching via `receive(case:)`):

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
