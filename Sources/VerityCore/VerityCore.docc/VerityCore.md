# ``VerityCore``

Pure Swift 6 TLA+ parser, expression evaluator, exhaustive BFS/DFS explicit-state model checker, Tarjan SCC liveness/fairness verifier (`WF`/`SF`), and action coverage analyzer.

## Overview

`VerityCore` has zero UI, Observation, or external dependencies and runs anywhere Swift 6 runs.

## Topics

### Parsing & Formatting
- ``TLALexer``
- ``TLAParser``
- ``TLAConfigParser``
- ``TLAFormatter``

### Evaluation & Model Checking
- ``TLAValue``
- ``TLAState``
- ``TLAEvaluator``
- ``TLAModelChecker``
- ``TLALivenessChecker``
- ``ModelCheckOptions``
- ``ModelCheckResult``
- ``CoverageReport``
- ``TLADiagnostics``
