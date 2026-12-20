# ``VerityTesting``

Exhaustive finite-state model checking, liveness verification, and coverage analysis for ``Verity/StateMachine`` types inside `swift test`.

## Overview

Import `VerityTesting` in your test targets only. Call `machine.verify { ... }` using the declarative ``ProofBuilder`` DSL and KeyPath-based ``StatePredicate`` expressions to explore every reachable interleaving of your declared intents, concurrent background work completions, failures, and cancellation races (`simulateCancelRaces()`).

A result reports `passed` only when the declared model was explored completely. If `maxStates`, `maxDepth`, or `maxInFlightWork` cut the exploration short, the run fails with ``VerificationResult/boundsHit`` describing what was reached; declare `allowBoundedExploration()` to accept a bounded check instead (liveness is then reported as not checked). `maxStreamEmissions` is a modelling bound: reaching it is noted in the report but does not fail the run.

Liveness assumes only that in-flight, non-streaming work eventually completes. User intents, cancellations, and stream emissions are never assumed to happen. Use `simulateSilentCancellation()` if your app calls `ViewModel.cancelAllWork()` or cancels intents that have no `cancellationIntent`.

## Topics

### Fluent Proof DSL
- ``ProofBuilder``
- ``ProofRule``
- ``ProofGroup``
- ``StatePredicate``
- ``AllowedAction``
- ``ConditionalRule``
- ``TransitionInvariant``
- ``ReachabilityExpectation``

### Verification Results & Coverage
- ``VerificationOptions``
- ``VerificationResult``
- ``VerificationTrace``
- ``VerificationStep``
- ``VerificationEvent``
- ``ExplorationBound``
- ``StateMachineCoverage``
