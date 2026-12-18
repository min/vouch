# ``Verity``

A lightweight, Swift 6 strict-concurrency MVI runtime (`StateMachine` + `@Observable @MainActor ViewModel`) designed for formal verification with `VerityTesting`.

## Overview

`Verity` has **zero external dependencies** and does not link the model checker or TLA+ parser into your shipping app binary. Write your feature logic once as a pure ``StateMachine``, drive SwiftUI or UIKit with ``ViewModel``, and exhaustively prove safety and liveness properties in your test target using `VerityTesting`.

## Topics

### Core State Machine
- ``StateMachine``
- ``Executor``
- ``Invariant``
- ``Liveness``

### Self-Describing Work & Proof Payloads
- ``AsyncWork``
- ``SelfDescribingWork``
- ``ProofIgnored``

### Composition
- ``Compose``
- ``Scope``
- ``Reduce``
- ``CaseLens``
- ``AnyStateMachine``
- ``ScopedStateMachine``

### Runtime ViewModel & Observation
- ``ViewModel``
- ``ScopedViewModel``
- ``IntentHandle``
- ``IntentSink``
- ``ObservationToken``
