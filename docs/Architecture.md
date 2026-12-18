# Architecture (`Verity`)

`Verity` splits a feature into two simple parts:

1. **Your feature logic (`StateMachine`)** — A plain Swift struct that defines what `Intent`s (user or system events) your feature handles, how state updates, and which async tasks to run. It has no networking, timers, or UI code, so it's deterministic and directly verifiable.
2. **The live runner (`ViewModel`)** — Holds your state for SwiftUI or UIKit, runs async tasks in the background, cancels stale tasks, and feeds results back onto the main thread one at a time.

## How Data Flows

<p align="center">
  <img alt="Verity Architecture" src="../assets/verity-architecture.png" width="600">
</p>

1. **State updates happen immediately on `@MainActor`** so the UI reacts right away (e.g. showing a loading indicator or disabling a button against double-taps) before any background work begins.
2. **Async tasks run off `@MainActor` by default** via `Task.detached(priority:)` (`Executor.background`), keeping heavy CPU or network work from stalling UI frames. Use `Executor.mainActor` (or `AsyncWork.mainActor`) for quick UI-only effects like haptics or focus.
3. **Results come back one at a time on `@MainActor`:** Multiple background tasks can run in parallel, never mutate `State` directly, and deliver their completion results serially through your state update function.

## Keeping Production Payloads Out of BFS (`@ProofIgnored`)

Wrap runtime-only data (`[Order]`, `Date`, error descriptions) in `@ProofIgnored` so `ViewModel` keeps the real values at runtime while `VerityTesting` excludes them from `Equatable`/`Hashable` during state-space exploration:

```swift
struct State: Hashable, Sendable {
    var phase: Phase = .idle
    @ProofIgnored var items: [Order] = []
    @ProofIgnored var lastSyncedAt: Date? = nil
}
```

## Self-Describing Async Work (`AsyncWork`)

Use `AsyncWork<Operation, Intent>` to declare work items alongside their completion intents, execution thread, and cancellation group — eliminating manual `outcomes(of:)`, `executor(for:)`, and `do/catch` wiring:

```swift
typealias Work = AsyncWork<Operation, Intent>

return [
    .throwing(
        .fetchDashboard(generation: gen),
        onSuccess: .fetchSucceeded(generation: gen),
        onFailure: .fetchFailed(generation: gen),
        executor: .background(priority: .userInitiated),
        cancelGroup: "fetch",
        cancelsPrevious: true
    )
]
```

## Feature Composition (`Compose` + `Scope`)

Compose independent child `StateMachine`s into a parent domain with `Compose`, `Scope`, `CaseLens`, and cross-feature `Reduce` blocks. All child reducers, cancellation rules, `Executor` policies, invariants, and liveness properties lift automatically into the parent.
