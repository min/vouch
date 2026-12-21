# VerityTCA

Runs a Verity `StateMachine` as a [Composable Architecture](https://github.com/pointfreeco/swift-composable-architecture) reducer, so a TCA app can adopt Verity one feature at a time: write the risky feature as a `StateMachine`, prove it with `VerityTesting`, and host it in the store you already have.

It is a separate package so that the core `Verity` package keeps no third-party runtime dependencies.

## Use

```swift
import ComposableArchitecture
import Verity
import VerityTCA

let store = Store(initialState: StateMachineFeature<FeedMachine>.State(FeedMachine())) {
    StateMachineFeature(FeedMachine(), run: { operation in try await api.perform(operation) })
}

store.send(.intent(.refresh))      // send an intent
store.send(.cancel(.refresh))      // cancel the work that intent started
store.machine.phase                // the machine's state
store.inFlight                     // work currently in flight
```

To compose it into a parent feature, scope to it like any other reducer:

```swift
Scope(state: \.feed, action: \.feed) {
    StateMachineFeature(FeedMachine(), run: { operation in try await api.perform(operation) })
}
```

The initializers mirror `ViewModel`'s: `run:` (the declared outcome is delivered for you), `execute:` (the handler returns the outcome), `stream:` (raw work and sink), a no-argument form for an `ExecutableStateMachine`, and one for machines with no work.

## What it guarantees

A proof models specific runtime rules. `StateMachineFeature` follows the same ones as `ViewModel`:

- An intent runs `reduce`, then cancels in-flight work matched by `shouldCancel` (evaluated on the new state) or superseded by a cancel group, then launches the work `reduce` returned.
- Work that was cancelled or has finished can never deliver late: in-flight work is tracked in `State.inFlight`, and anything sent by work that is no longer registered there is dropped.
- A work item's final intent deregisters it and is reduced in the same step.
- `.cancel(intent)` delivers the machine's `cancellationIntent(for:)` after cancelling, if it declares one.

This is checked, not assumed. `ConformanceTests` drives `ViewModel`, `StateMachineFeature` in a live `Store`, and a plain reference model with the same randomly generated scripts of intents, emissions, completions and cancellations, and requires identical state and in-flight work after every event. Both runtimes also share one implementation of outcome delivery (`AsyncWorkRunner` in `Verity`).

## Things to know

- **Testing.** Work identifiers come from TCA's `\.uuid` dependency and debounce sleeps on `\.continuousClock`, so an exhaustive `TestStore` works with `$0.uuid = .incrementing` and a `TestClock`.
- **Cancel identifiers are global in TCA.** Two live stores that both use `.incrementing` UUIDs would cancel each other's work. Use it in `TestStore`s only.
- **Contract violations** (a handler returning an undeclared outcome, or none) are reported through TCA's `reportIssue`: a runtime warning in Xcode and a failure in tests.
- **Not covered:** Verity's own composition, navigation and `@SharedValue` helpers are not bridged. Compose with TCA's tools on the TCA side. An existing TCA reducer cannot be proved by Verity, because its effects do not declare their outcomes.

## Installing

SwiftPM cannot depend on a package in a subdirectory of a repository by URL. For now, clone this repository and add the adapter by path:

```swift
.package(path: "path/to/verity/Adapters/VerityTCA")
```

## Dependencies and task-locals

`StateMachineFeature` runs work inside TCA effects, so `@Dependency` values and other task-locals reach it the way they reach any TCA effect. It does not apply Verity's `WorkContextBridge`; that exists for `ViewModel` and `TestDriver`, which have no effect system to carry context for them.
