# Architecture (`Verity`)

`Verity` separates your feature into a **pure state-machine blueprint** (`StateMachine`) and a **live runtime container** (`ViewModel`).

## The Loop

```text
User tap (Intent) ──▶ reduce(&state, intent:) ──▶ [Work]
                           ▲                        │
                           │                        ▼  (Task.detached off @MainActor)
              onSuccess / onFailure Intent ◀── ViewModel executes Work
```

1. **`reduce(_:intent:)` runs synchronously on `@MainActor`** so UI feedback is immediate and double-tap / reentrancy guards take effect atomically before any async task begins.
2. **Async `Work` runs off `@MainActor`** by default via `Task.detached(priority:)` (`Executor.background`), preventing expensive CPU or I/O work from stalling UI frames. Use `Executor.mainActor` (or `AsyncWork.mainActor`) for lightweight UI effects like haptics or focus.
3. **Reconciliation is serialized on `@MainActor`:** Multiple background tasks execute in parallel, never mutate `State` directly, and deliver completion `Intent`s back onto `@MainActor` one at a time.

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
