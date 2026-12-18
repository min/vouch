# ``VerityTesting``

Exhaustive finite-state model checking, liveness verification, and coverage analysis for ``Verity/StateMachine`` types inside `swift test`.

## Overview

Import `VerityTesting` in your test targets only. Call `machine.verify { ... }` using the declarative ``ProofBuilder`` DSL to explore every reachable interleaving of your declared intents, concurrent background work completions, failures, and cancellation races (`allowCancelRaces: true`).

## Topics

### Declarative Proof DSL
- ``ProofBuilder``
- ``ProofRule``
- ``Action(_:when:maxTimes:)``
- ``Action(anyOf:when:maxTimes:)``
- ``UserIntents(maxTimes:_:)``
- ``OnWork(_:)``
- ``Always(_:_:)``
- ``Never(_:_:)``
- ``Eventually(_:_:)``
- ``LeadsTo(_:from:to:)``
- ``AlwaysEventually(_:_:)``
- ``Options(maxStates:maxDepth:maxInFlightWork:checkDeadlock:checkLiveness:allowCancelRaces:strategy:)``

### Verification Results & Coverage
- ``VerificationOptions``
- ``VerificationResult``
- ``VerificationTrace``
- ``VerificationStep``
- ``VerificationEvent``
- ``StateMachineCoverage``
