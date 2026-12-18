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

# Emit standard Java-TLC-compatible .tla and .cfg from Swift
swift run verity transpile Examples/TokenRefreshActor.swift

# Machine-readable JSON output + generated regression test
swift run verity Examples/Counter.swift --format json
swift run verity Examples/Counter.swift --emit-test
```

## Swift `actor` Reentrancy Verification

For `actor` types with `async` methods, `VerityTranspiler`'s `ActorSplitter` splits every `await` suspension point into `pc`-indexed atomic steps across `@Tasks(N)` concurrent tasks and persists task-local variables across `await` boundaries — catching check-then-act and lost-update reentrancy bugs that compile with zero warnings under Swift 6.

## Supported Options

| Flag | Description |
|---|---|
| `--config <file.cfg>` | Explicit `.cfg` file for `.tla` inputs |
| `--tasks <N>` | Concurrent task count for `actor` verification (default: `2`) |
| `--max-states <N>` | Maximum distinct states to explore (default: `200000`) |
| `--max-depth <N>` | Maximum BFS/DFS depth |
| `--strategy <bfs\|dfs>` | Search strategy (default: `bfs`) |
| `--no-deadlock` | Disable deadlock detection |
| `--no-liveness` | Skip temporal/liveness checking |
| `--coverage` | Print per-action hit-count coverage and flag `0`-hit dead actions |
| `--emit-tla` | Print generated `.tla` and `.cfg` |
| `--emit-test` | Print a `swift-testing` regression skeleton on failure |
| `--format <text\|json>` | Output format (default: `text`) |
