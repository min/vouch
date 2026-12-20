# Example features

Two complete features. Each one has a `StateMachine`, a SwiftUI screen and a UIKit screen driven by the same view model, proofs that run against that exact machine, and runtime tests with fake services.

```bash
cd Examples/Apps
swift test                                   # proofs + runtime tests
xcodebuild -scheme VerityExamples \
  -destination 'generic/platform=iOS Simulator' build   # compiles the UIKit screens
```

## Search (`Sources/VerityExamples/Search`)

Search-as-you-type with debounce, pagination, pull-to-refresh and retry.

| File | What it shows |
|---|---|
| `SearchMachine.swift` | Debounced work, a cancel group so only one request is in flight, branching outcomes, and a `ProofKey` so the result list stays out of the state space |
| `SearchView.swift` | SwiftUI: `.searchable` bound to an intent, `.refreshable` awaiting the intent's work |
| `SearchViewController.swift` | UIKit: three `observeState` blocks, each re-running only for the fields it reads, feeding a diffable data source |

`SearchProofTests` explores every ordering of typing two queries, clearing the field, scrolling, refreshing, retrying, and responses arriving late after a cancel (about 14,000 states, under five seconds). It proves the results on screen always answer the query on screen, that "load more" and refresh never overlap, and that every spinner eventually stops.

Two things the proofs found:

- **A bug in the first draft of this example.** The machine cancelled the in-flight request on every `.queryChanged`. Re-submitting the same text left the state untouched but cancelled the request, so the screen stayed on "Searching…" forever. The liveness rule reported it as a four-step trace. The fix is the comment on `shouldCancel`.
- **The classic stale-response bug**, kept behind `SearchMachine(rejectsStaleResponses: false)`. The proof fails with the interleaving: search "a", type "b", and "a" answers after "b" started. A second test shows the same buggy machine *passes* when late responses are not explored, which is why this bug survives ordinary testing.

## Checkout (`Sources/VerityExamples/Checkout`)

Authorize, optionally pass a bank challenge, capture. The user can cancel while authorizing and pay again.

| File | What it shows |
|---|---|
| `CheckoutMachine.swift` | `cancellationIntent` for a cancellable step, a deliberately non-cancellable step, attempt tagging, retry of the same attempt |
| `CheckoutView.swift` | SwiftUI: a sheet presented exactly while the machine is in `.challenge`; cancel via `viewModel.cancel(.tapPay)` |
| `CheckoutViewController.swift` | UIKit: the same flow with an alert controller kept in step with the machine |

`CheckoutProofTests` proves that no ordering of taps, cancels, challenge results and late responses captures more than once or captures an attempt other than the one on screen. With `CheckoutMachine(checksAttempt: false)` the proof finds the failure: pay, cancel, pay again, and the cancelled attempt's authorization arrives late and gets charged.

## Runtime tests

`RuntimeTests` drives the real view models with fake services: fast typing sends one request, pages load once, a slow response for an old query is dropped, a cancelled payment attempt is never captured. The proofs cover every ordering of the state logic; these check the wiring to real async work.

## Running the screens (`Demo`)

`Demo` is a small iOS app that hosts all four screens with in-memory services, plus UI tests that type, scroll and tap through them in the simulator. The Xcode project is generated with [XcodeGen](https://github.com/yonaskolb/XcodeGen):

```bash
cd Examples/Apps/Demo
xcodegen generate
open VerityExamplesDemo.xcodeproj        # run the Demo scheme, or:
xcodebuild test -project VerityExamplesDemo.xcodeproj -scheme Demo \
  -destination 'platform=iOS Simulator,name=iPhone 17'
```

The UI tests cover, for both the SwiftUI and the UIKit screen: searching, scrolling through three pages, and an empty result; a payment that needs a bank challenge; cancelling an authorization and paying again; and a declined card. Set `DEMO_PAYMENT` to `challenge`, `declined` or `slow` in the scheme's environment to try those paths by hand. These tests are not part of CI.
