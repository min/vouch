# Architecture (`Vouch`)

`Vouch` splits a feature into two simple parts:

1. **Your feature logic (`StateMachine`)** — A plain Swift struct that defines what `Intent`s (user or system events) your feature handles, how state updates, and which async tasks to run. It has no networking, timers, or UI code, so it's deterministic and directly verifiable.
2. **The live runner (`ViewModel`)** — Holds your state for SwiftUI or UIKit, runs async tasks in the background, cancels stale tasks, and feeds results back onto the main thread one at a time.

## How Data Flows

<p align="center">
  <img alt="Vouch Architecture" src="../assets/vouch-architecture.png" width="600">
</p>

1. **State updates happen immediately on `@MainActor`** so the UI reacts right away (e.g. showing a loading indicator or disabling a button against double-taps) before any background work begins.
2. **Async tasks run off `@MainActor` by default** on Swift's cooperative background thread pool (`Executor.background`) while preserving caller `@TaskLocal`s, keeping heavy CPU or network work from stalling UI frames. Use `Executor.mainActor` (or `AsyncWork.mainActor`) for quick UI-only effects like haptics or focus; this requires passing an `onMainActor:` handler to `ViewModel`, otherwise the runtime reports an issue and runs the work with the background handler.
3. **Results come back one at a time on `@MainActor`:** Multiple background tasks can run in parallel, never mutate `State` directly, and deliver their completion results serially through your state update function.

## Keeping Production Payloads Out of BFS (`ProofKey`, `@ProofIgnored`, & `execute:`)

`StateMachine.State` only requires `Equatable & Sendable`. When `State` is `Hashable`, `ProofKey` defaults to `State` automatically. For data-heavy screens holding non-`Hashable` or unbounded runtime payloads (`[ChatMessage]`, arbitrary `String` drafts, `String?` status lines), define a compact `ProofKey: Hashable & Sendable` and implement `proofKey(for:)`:

```swift
struct State: Equatable, Sendable {
    var messages: [ChatMessage] = []
    var draft = ""
    var isLoading = false
    var generation = 0
}

struct ProofKey: Hashable, Sendable {
    let hasMessages: Bool
    let hasDraft: Bool
    let isLoading: Bool
    let generation: Int
}

func proofKey(for state: State) -> ProofKey {
    ProofKey(
        hasMessages: !state.messages.isEmpty,
        hasDraft: !state.draft.isEmpty,
        isLoading: state.isLoading,
        generation: state.generation
    )
}
```

With `ProofKey`, your reducer branches directly on real production fields (`!state.draft.isEmpty`, `!state.messages.isEmpty`) with no shadow booleans, `ViewModel` gets full per-field `Equatable` observation tracking on every payload field, and `VouchTesting` deduplicates BFS strictly on `ProofKey` while running `reduce` and all invariants on full `State`.

If you link the optional `VouchMacros` target, `@ProofKey` generates the nested `struct ProofKey`, `var proofKey`, and `ProofKeyProjectable` conformance automatically so you don't hand-write mechanical 1-to-1 field copies:

```swift
@ProofKey
struct State: Equatable, Sendable {
    var isLoading = false
    var generation = 0
    @ProofProjected(.isNonEmpty, as: "hasMessages") var messages: [ChatMessage] = []
    @ProofProjected(.isPresent, as: "isWorking") var workingLine: String?
    @ProofExcluded var conversationId = ""
}
// In your StateMachine:
typealias ProofKey = State.ProofKey // `proofKey(for:)` is provided automatically!
```

For simpler features whose `State` is already `Hashable` and only carries one or two opaque runtime fields (`Date`, error descriptions), you can also wrap individual fields in `@ProofIgnored`:

```swift
struct State: Hashable, Sendable {
    var phase: Phase = .idle
    @ProofIgnored var items: [Order] = []
    @ProofIgnored var lastSyncedAt: Date? = nil
}
```

`ProofIgnored` supports `@dynamicMemberLookup`, unlabeled initialization (`ProofIgnored(items)` / `.init(items)`), and nil, string, array, boolean, and integer literals so `Intent` cases can carry runtime payloads ergonomically (`case loaded(items: ProofIgnored<[Order]> = [])`). Use `ViewModel(machine, onStream: ..., execute: { op in ... })` (and the matching `TestDriver(..., execute:)` initializer), or conform your machine to `ExecutableStateMachine` to co-locate `execute(_:)`, `stream(_:send:)`, and `executeOnMainActor(_:)` right on the feature using `@Service` and launch with `ViewModel(MyMachine())` / `TestDriver(MyMachine())`. Vouch validates at runtime that every returned intent matches a declared outcome. Returning `nil` for single-shot work that declares outcomes delivers nothing and reports a runtime issue (unless the task was cancelled), because proofs assume such work always completes with one of them.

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

## Feature Composition & Navigation (`Compose`, `ComposedStateMachine`, `Scope`, `IfPresent`, `IfCase`, `ForEachChild`, `ForEachStack`)

Compose independent child `StateMachine`s into a parent domain with `Compose` or declarative `ComposedStateMachine` (`var body: [StateMachineComponent<State, Intent, Work>]`) and cross-feature `Reduce` blocks:

- **`Scope`**: Static child feature always present on parent state.
- **`IfPresent`**: Optional child (`Child.State?`, e.g., sheets/modals/alerts) — automatically cancels all in-flight child work on dismissal and conditionally lifts child invariants and liveness properties.
- **`IfCase`**: Enum destination switching (`Destination.editor(Editor.State)`) — automatically cancels old case work when switching cases and conditionally lifts child invariants and liveness properties.
- **`ForEachChild`**: Dynamic collections backed by `IdentifiedList<Child.State>` — automatically cancels removed row work while leaving sibling rows untouched, and lifts child invariants and liveness properties. `IdentifiedList` keeps IDs unique, so it is a `RandomAccessCollection` but not a `MutableCollection`; reorder it with its own `sort(by:)`, `reverse()`, `swapAt`, `shuffle()`, `partition(by:)`, and `move(fromOffsets:toOffset:)`.
- **Work metadata & `ProofKey`s survive composition**: a child's debounce, cancel group, streaming flag, and `proofKey(for:)` projection are lifted automatically through `Scope`/`IfPresent`/`IfCase`/`ForEachChild`/`ForEachStack` (`Compose.autoProjected`, `Compose(initialState:parentProofKey:)`, and `ComposedStateMachine where ProofKey == CompositeProofKey`).
- **`ForEachStack`**: Push/pop navigation stacks backed by `NavigationPathState<Child.State>` and `StackIntent` — automatically cancels popped screen work and lifts child invariants and liveness properties.
- **Optional `VouchMacros` (`@CaseLenses`, `@ObservableState`, `@ProofKey`)**: `@CaseLenses` synthesizes `static var <case>Lens` and `var is<Case>: Bool` on `enum`s; `@ObservableState` synthesizes per-field `Observation` invalidation; `@ProofKey` synthesizes nested `ProofKey` projections with `@ProofProjected` and `@ProofExcluded`.

## Streaming Work, Debounce & Testable Clock

- **`AsyncWork.stream` (unbounded & finite)**:
  - Unbounded subscriptions (`AsyncWork.stream(_:emits:)`, e.g., WebSockets, timers, notifications) emit multiple intents until cancelled — bounded in proofs via `maxStreamEmissions(_:)` and never assumed to emit under liveness.
  - Finite streams (`AsyncWork.stream(_:emits:onComplete:)`, `onSuccess:onFailure:`, `onFinish:`, e.g., SSE replies, chunked uploads) emit zero or more intermediate events and terminate with a declared completion outcome that removes the stream from in-flight work. Terminal outcomes remain enabled even after `maxStreamEmissions`, are treated as fair completions under liveness, and auto-deliver `onComplete`/`onSuccess`/`onFailure` when `onStream` returns or throws unless `sink.finish(with:)` was already called. A stream declared with several `onFinish:` outcomes has nothing to auto-deliver, so its handler must call `sink.finish(with:)`; ending without it, or throwing from a stream that declares no failure outcome, reports a runtime issue.
- **`AsyncWork.debounced`**: Waits a `Duration` on `ViewModel`'s `VouchClock` (defaults automatically to `@Service(\.clock)`) and automatically cancels superseded work in its `cancelGroup`.
- **`TestClock`**: Virtual time for tests. Work started by `ViewModel` runs on another executor, so call `await clock.waitForSleepers()` before `await clock.advance(by:)` to be sure the debounce has reached its sleep.
- **`AsyncWork.branching`**: Work with several declared outcomes (from either an explicit `[Intent]` array or a `CaseIterable` enum). Proofs explore every outcome; at runtime `ExecutableStateMachine.execute`, `execute:`, or `onBranch:` performs the operation and returns which outcome happened. Without one, multi-outcome work delivers nothing and reports an issue — the runtime never guesses.

### Composing by hand (`AsyncWork.map`, `reduceMapped`, `reduceOptional`)

When a parent's `reduce` forwards to a child `ExecutableStateMachine` directly, without `Compose`, the child's work has to be lifted into the parent's `Operation` and `Intent` types:

```swift
case .child(let childIntent):
    return Child().reduceOptional(
        &state.child,                       // Child.State?; returns [] while nil
        intent: childIntent,
        operation: Operation.child,
        intent: Intent.child,
        cancelGroupPrefix: "modal"          // child group "load" becomes "modal.load"
    )
```

- `AsyncWork.map(operation:intent:cancelGroupPrefix:)` lifts one work item and keeps its kind, declared outcomes, executor, debounce and cancel behaviour. `reduceMapped` and `reduceOptional` run the child's `reduce` and map everything it returns.
- `executeMapped`, `executeOnMainActorMapped` and `streamMapped` run a child operation and map what it delivers; `IntentSink.map` does the same for a sink.
- `shouldCancelMapped` asks the child whether to cancel a parent work item. The child sees its operation and (unprefixed) cancel group, not the work's declared outcomes.

Prefer `Compose` / `ComposedStateMachine` when they fit: they also cancel a dismissed child's work and lift its invariants into proofs. The helpers above do neither.

## App Ecosystem (`@Service`, `SharedBox`, `@SharedValue`, Alerts & Instrumentation)

- **Task-local DI (`ServiceKey`, `ServiceValues`, `@Service`, `withServices`, `unimplementedService`)**: Zero-dependency `@TaskLocal` dependency injection with built-in `\.clock` and `\.dismiss` (`DismissEffect` / `withDismiss`) services, plus `unimplementedService(_:)` / `unimplementedService(_:returning:)` helpers for `testValue` endpoints that fail loudly via `\.runtimeIssue` when a test forgets `withServices`.
- **Task-locals in work (`WorkContextBridge`)**: Background work starts from the task that called `send`, so it inherits that task's `@TaskLocal` values while still running off the main actor. Values that were only set while the `ViewModel` was created (a `swift-dependencies` scope, a tracing span) are not in effect when a later tap sends an intent. A `WorkContextBridge` carries them over: its `capture` closure runs once when the `ViewModel` or `TestDriver` is created and returns a runner that re-establishes the context around every work task. Set one per scope with `withServices { $0.workContext = bridge }`, or once per process with `WorkContextBridge.registerDefault(_:)`. The runner must call its body exactly once. A default registered after a `ViewModel` exists does not affect that `ViewModel`.
- **Shared & Persisted State (`SharedBox`, `@SharedValue`)**: Thread-safe reactive shared state (`values: AsyncStream<Value>`) backed by `InMemoryPersistence`, `UserDefaultsPersistence`, or atomic `FilePersistence`, plus `@SharedValue` for embedding in `State` structs with pure value semantics during proofs. A `ViewModel` whose state embeds a box re-notifies its observers when that box changes, whether the write came from its own reducer or from elsewhere.
- **Alerts & Confirmation Dialogs**: Value-type `AlertState`, `ConfirmationDialogState`, `DialogButton`, and `DialogIntent` with SwiftUI `.vouchAlert` / `.vouchConfirmationDialog` modifiers.

## Synchronous Delegate Events (`DelegatingStateMachine`)

For one-shot coordinator or parent signals (dismissal, navigation, confirmation callbacks) that do not belong in persistent `State`, conform to `DelegatingStateMachine` and implement `reduce(_:intent:events:)`:

```swift
struct EditorMachine: ExecutableStateMachine, DelegatingStateMachine {
    enum Delegate: Equatable, Sendable { case saved(String), cancelled }

    func reduce(_ state: inout State, intent: Intent, events: inout [Delegate]) -> [AsyncWork<Operation, Intent>] {
        // Mutate state, append synchronous signals to `events`, and return async work as usual.
    }
}
```

- **Zero proof overhead**: `DelegatingStateMachine` satisfies `StateMachine.reduce(_:intent:)` automatically, so `.verify { ... }` proofs work unchanged.
- **`ViewModel(..., onDelegate:)`**: Commits the new `state` first and then delivers emitted `Delegate` events synchronously on `@MainActor` in emission order.
- **`TestDriver`**: Automatically captures emitted delegates for any `DelegatingStateMachine` via `driver.delegates`, `driver.takeDelegates()`, `driver.clearDelegates()`, and `try driver.expectDelegates([...])`, and fails `finish()` in `.full` exhaustivity mode if unasserted delegates remain.
- **Parent-child composition**: `reduceDelegating` and `reduceOptionalDelegating` lift a delegating child's `AsyncWork` into the parent domain and return `(work:delegates:)` in a single call.
- **Debug & Profiling Wrappers**: Chain `.printChanges("Feature")` for field-level console diffs or `.signpost()` for `OSSignposter` Instruments intervals on any `StateMachine`.

## What Observers See

`ViewModel` notifies `observe`, `states`, `StateSlice`, scoped view models, and SwiftUI when the state changes, including changes that proofs deliberately ignore:

- A change confined to `@ProofIgnored` fields still notifies. If the ignored payload is not `Equatable`, the runtime cannot tell whether it changed and notifies on every dispatch, so prefer `Equatable` payloads.
- With `@ObservableState`, stored fields are tracked individually using presentation equality (so nested `@ProofIgnored` and `@SharedValue` changes still invalidate observers); computed properties and top-level `@ProofIgnored` / `@SharedValue` fields fall back to whole-state tracking.
- A work item's outcome is delivered and its task deregistered in the same main-actor turn, so `cancel(_:)` can never cancel work whose result has already been applied. Cancelling an intent that is still queued drops it without dispatching its `cancellationIntent`.
- `withServices { ... }` overrides in effect when a `ViewModel` is created or an intent is sent are visible inside the work handlers that intent starts.
- Misuse that cannot be caught at compile time (a missing `onBranch:` or `onMainActor:`) is reported through the `\.runtimeIssue` service, which prints to standard error by default.
