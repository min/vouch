# Writing Formal Proofs (`VerityTesting`)

Import `VerityTesting` in your test target and call `.verify { ... }` on any `StateMachine`.

<p align="center">
  <img alt="Unit Tests vs. Verity Formal Proofs" src="../assets/verity-verification-flow.png" width="600">
</p>

## Declarative Proof DSL

```swift
import Testing
import VerityTesting

@Test func verifyDashboard() {
    let result = DashboardMachine().verify {
        // 1. Declared intents to explore (with optional preconditions & invocation budgets)
        Action(.refresh, when: { $0.phase != .loading }, maxTimes: 2)
        Action(anyOf: [.selectFilter(.all), .selectFilter(.active)], maxTimes: 2)

        // 2. Safety invariants (must hold in EVERY reachable state)
        Always("settledFilterMatchesSelection") { state in
            state.isFiltering || state.displayedFilter == nil || state.displayedFilter == state.filter
        }
        Never("displayedFilterDuringFailure") { state in
            state.phase == .failed && state.displayedFilter != nil
        }

        // 3. Liveness properties (must eventually happen under weak fairness)
        LeadsTo("loadingAlwaysSettles", from: { $0.phase == .loading }, to: { $0.phase != .loading })
        LeadsTo("filteringAlwaysSettles", from: \.isFiltering, to: { !$0.isFiltering })

        // 4. Stress-test non-cooperative background cancel races
        Options(allowCancelRaces: true)
    }

    #expect(result.passed, "\(result.report)")
}
```

## Reading Counterexamples & Coverage Reports

- **`result.report`**: Prints the minimal step-by-step trace using `Mirror` field-level diffs (`* phase: idle -> loading`) while omitting `@ProofIgnored` fields.
- **`result.swiftTestSnippet`**: Generates a deterministic `@Test` regression skeleton reproducing the exact counterexample.
- **`result.coverage` / `result.coverageReport`**: Lists hit counts for every user intent, work outcome, and external cancellation, flagging unreachable `0`-hit actions (`<-- UNREACHABLE (0 hits)`).

## Cancel-Race Verification (`allowCancelRaces: true`)

On real background threads, a task can finish and queue its result right as `cancel()` fires on `@MainActor`. Enabling `Options(allowCancelRaces: true)` explores both clean cancellation and the late-delivery race, proving your reducer guards state defensively rather than relying solely on task cancellation.
