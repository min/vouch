# CLI, Swift Actor Reentrancy & Raw TLA+ (`verity`)

The `verity` CLI verifies both `.swift` files (transpiled via `VerityTranspiler`) and standalone `.tla` + `.cfg` files (executed natively on `VerityCore`, zero JVM required).

## Commands

```bash
# Check a Swift spec or actor (default: 2 concurrent tasks for actors)
swift run verity Examples/TokenRefreshActor.swift
swift run verity Examples/TokenRefreshActorFixed.swift --coverage

# Check a raw .tla + sibling .cfg file
swift run verity Examples/DieHard.tla
swift run verity Examples/Mutex.tla --coverage

# Emit the generated .tla and .cfg from Swift
swift run verity transpile Examples/TokenRefreshActor.swift

# Machine-readable JSON output + generated regression test
swift run verity Examples/Counter.swift --format json
swift run verity Examples/Counter.swift --emit-test
```

## Swift `actor` Reentrancy Verification

For `actor` types with `async` methods, `VerityTranspiler`'s `ActorSplitter` splits every statement-level `await` into `pc`-indexed atomic steps across `@Tasks(N)` concurrent tasks and persists task-local variables across `await` boundaries — catching check-then-act and lost-update reentrancy bugs that compile with zero warnings under Swift 6.

## Supported Options

| Flag | Description |
|---|---|
| `--config <file.cfg>` | Explicit `.cfg` file for `.tla` inputs (must exist) |
| `--tasks <N>` | Concurrent task count for `actor` verification (default: `2`) |
| `--max-states <N>` | Maximum distinct states to explore (default: `200000`) |
| `--max-depth <N>` | Maximum BFS/DFS depth |
| `--strategy <bfs\|dfs>` | Search strategy (default: `bfs`; only `bfs` gives shortest counterexamples) |
| `--no-deadlock` | Disable deadlock detection |
| `--no-liveness` | Skip temporal/liveness checking |
| `--coverage` | Print per-action hit-count coverage and flag `0`-hit dead actions |
| `--emit-tla` | Print generated `.tla` and `.cfg` |
| `--emit-test` | Print a `swift-testing` regression skeleton on failure |
| `--format <text\|json>` | Output format (default: `text`). With `json`, stdout is a single JSON document; `--emit-tla` / `--emit-test` output is embedded as `tla`, `cfg`, and `swiftTest` fields |

## Outcomes and Exit Codes

| Exit code | Outcome | Meaning |
|---|---|---|
| `0` | `PASS` | Every reachable state was explored and no property was violated |
| `1` | `FAIL` | An invariant, deadlock, or temporal property was violated; a counterexample is printed |
| `2` | error | Bad usage, unreadable input, or a parse/transpile/evaluation error |
| `3` | `INCOMPLETE` | `--max-states` or `--max-depth` cut the search short. Nothing was proved and temporal properties were not checked |

JSON output carries the same information in `passed`, `complete`, and `outcome`. A spec with no invariants or properties (for example a `.tla` file with no `.cfg` beside it) prints a `WARNING:` on stderr, since only deadlock freedom is being checked.

## Supported Swift Subset

The transpiler models a deliberately small subset of Swift. Anything outside it is a transpile error naming the construct and its location; nothing is silently skipped.

**Modelled**

- One `struct` or `actor` per file (top-level `enum`s may sit beside it), or a file of top-level `var`s and `func`s.
- Stored properties with simple value types: integers, booleans, enums, arrays, sets, and dictionaries.
- Assignment and compound assignment, `if`/`else`, `switch`, `guard ... else { return }`, `return`, and `throw` (which ends the action like `return`).
- `append`/`insert`/`remove`/`removeFirst`, `.toggle()`, `.isEmpty`, `.count`, `.contains`, with or without a `self.` prefix.
- Integer `/` and `%` with Swift's truncating semantics.
- Nondeterminism with `choose(in:)` and `either(...)`; `assume(...)`.
- `Bool` computed properties are the spec's invariants.
- A `guard` at the very start of a method is its enabling condition: the action simply cannot fire while it is false. If no action can fire, that is reported as a deadlock unless the spec is marked `@NoDeadlock` or you pass `--no-deadlock`.

**`await` in actors.** These statement forms are split into separate atomic steps, including inside `if`/`else`, `guard`-`else`, `switch` cases, and `either` bodies:

```swift
await f()
try await f()
_ = await f()
return await f()
let x = await choose(in: 1...3)
x = await choose(in: 1...3)
```

An `await` anywhere else (in a condition, as an operand or argument) is rejected. So is using the result of an arbitrary awaited call, such as `value = await compute(old)`: the call's result has no model. Read what you need into a local, `await`, then write, or model the result with `await choose(in:)`.

**Rejected**

`do`/`catch`, `defer`, `repeat`, `for`, `while`, `Task { }`, `continue`, `fallthrough`, function parameters (model inputs with `choose(in:)`), string interpolation, calls to the type's own methods or to unknown functions, and more than one type per file.

## TLA+ Notes

`VerityCore` implements the subset of TLA+ that the examples and tests exercise; unsupported operators and temporal formula shapes produce an error. Two behaviours worth knowing:

- As in TLC, invariants are checked on initial and successor states even when a `CONSTRAINT` excludes them from further exploration.
- Emitted modules are valid input for TLC as well as `VerityCore`; the modules generated for the actor examples are part of the [TLC conformance corpus](#conformance-with-tlc). Swift's `nil` is emitted as a model value (`CONSTANT Nil`, with `Nil = Nil` in the `.cfg`), which is unequal to every other value.
- As in TLC, comparing values of different basic kinds (`7 = "done"`, `TRUE = 1`) is an error, not `FALSE`.

## Conformance with TLC

Verity's TLA+ engine is a reimplementation, so it is checked against the reference implementation, [TLC](https://github.com/tlaplus/tlaplus).

- `Tests/TLCConformance/specs` holds hand-written TLA+ specs covering safety, deadlock, action properties, weak and strong fairness, liveness, and the value semantics where reimplementations usually drift (sequences as functions, records as functions, negative `%` and `\div`, set equality).
- `Tests/TLCConformance/transpiled` holds the TLA+ that the Swift transpiler generates for the actor examples in `Examples/`. A test pins these files to the transpiler's current output.
- `Scripts/tlc-conformance.py` runs TLC (pinned version, checksum verified) on every spec and writes `Tests/TLCConformance/expected.json`.
- `TLCConformanceTests` requires Verity's engine to match that file for each spec: the same verdict, the same violated property, the same number of distinct states on a pass, and the same counterexample length for safety violations. Where TLC cannot evaluate a spec, Verity must refuse it too.
- CI re-runs TLC and fails if `expected.json` is out of date, so the expectations cannot drift from what TLC says.

The Swift tests need no Java. To regenerate after adding a spec or changing the transpiler (needs Java 11+):

```bash
Scripts/tlc-conformance.py --transpile
```

What this does not establish: agreement is shown for the specs in the corpus, not for TLA+ in general. Features the engine does not support (`RECURSIVE` operators, operators taking operators as arguments) are listed in `TLCConformanceTests.unsupported`; the test requires the engine to refuse those specs with an error and never return a verdict.
