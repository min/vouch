# ``VerityTesting``

Exhaustive finite-state model checking, liveness verification, and coverage analysis for ``Verity/StateMachine`` types inside `swift test`.

## Overview

Import `VerityTesting` in your test targets only. Call `machine.verify { ... }` using the declarative ``ProofBuilder`` DSL and KeyPath-based ``StatePredicate`` expressions to explore every reachable interleaving of your declared intents, concurrent background work completions, failures, and cancellation races (`simulateCancelRaces()`).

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
- ``StateMachineCoverage``
