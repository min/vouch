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

## Feature Composition & Navigation (`Compose`, `Scope`, `IfPresent`, `IfCase`, `ForEachChild`, `ForEachStack`)

Compose independent child `StateMachine`s into a parent domain with `Compose` and cross-feature `Reduce` blocks:

- **`Scope`**: Static child feature always present on parent state.
- **`IfPresent`**: Optional child (`Child.State?`, e.g., sheets/modals/alerts) — automatically cancels all in-flight child work on dismissal and conditionally lifts child invariants and liveness properties.
- **`IfCase`**: Enum destination switching (`Destination.editor(Editor.State)`) — automatically cancels old case work when switching cases and conditionally lifts child invariants and liveness properties.
- **`ForEachChild`**: Dynamic collections backed by `IdentifiedList<Child.State>` — automatically cancels removed row work while leaving sibling rows untouched.
- **`ForEachStack`**: Push/pop navigation stacks backed by `NavigationPathState<Child.State>` and `StackIntent` — automatically cancels popped screen work.
- **Optional `VerityMacros` (`@CaseLenses`, `@ObservableState`)**: `@CaseLenses` synthesizes `static var <case>Lens` and `var is<Case>: Bool` on `enum`s; `@ObservableState` synthesizes per-field `Observation` invalidation so SwiftUI views only re-render when fields they actually read change.

## Streaming Work, Debounce & Testable Clock

- **`AsyncWork.stream`**: Long-lived subscriptions (WebSockets, notifications, timers) that emit multiple intents until cancelled — executed via `onStream` in `ViewModel` and bounded in proofs via `maxStreamEmissions(_:)`.
- **`AsyncWork.debounced`**: Waits a `Duration` on `ViewModel`'s `VerityClock` (defaults automatically to `@Service(\.clock)`) and automatically cancels superseded work in its `cancelGroup`.

## App Ecosystem (`@Service`, `SharedBox`, `@SharedValue`, Alerts & Instrumentation)

- **Task-local DI (`ServiceKey`, `ServiceValues`, `@Service`, `withServices`)**: Zero-dependency `@TaskLocal` dependency injection with built-in `\.clock` and `\.dismiss` (`DismissEffect` / `withDismiss`) services.
- **Shared & Persisted State (`SharedBox`, `@SharedValue`)**: Thread-safe reactive shared state (`values: AsyncStream<Value>`) backed by `InMemoryPersistence`, `UserDefaultsPersistence`, or atomic `FilePersistence`, plus `@SharedValue` for embedding in `State` structs with pure value semantics during proofs.
- **Alerts & Confirmation Dialogs**: Value-type `AlertState`, `ConfirmationDialogState`, `DialogButton`, and `DialogIntent` with SwiftUI `.verityAlert` / `.verityConfirmationDialog` modifiers.
- **Debug & Profiling Wrappers**: Chain `.printChanges("Feature")` for field-level console diffs or `.signpost()` for `OSSignposter` Instruments intervals on any `StateMachine`.
