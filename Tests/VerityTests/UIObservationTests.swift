import Foundation
import Observation
import Testing
import Verity

#if canImport(AppKit)
    import AppKit
#elseif canImport(UIKit)
    import UIKit
#endif

private struct UIChatLikeMachine: StateMachine {
    struct NestedChild: Hashable, Sendable {
        var badge = 0
        var subtitle = ""
    }

    struct StreamBox: Hashable, Sendable {
        var isActive = false
        @ProofIgnored var liveText = ""
    }

    struct State: Hashable, Sendable {
        var count = 0
        var draft = ""
        var title = "Chat"
        var child = NestedChild()
        var stream = StreamBox()
        @ProofIgnored var messages: [String] = []
        @SharedValue var theme: String

        var canSend: Bool {
            !draft.isEmpty
        }

        init(themeBox: SharedBox<String> = SharedBox(wrappedValue: "light")) {
            _theme = SharedValue(box: themeBox)
        }
    }

    enum Intent: Hashable, Sendable {
        case increment
        case noop
        case setDraft(String)
        case setTitle(String)
        case appendMessage(String)
        case streamDelta(String)
        case setBadge(Int)
        case setSubtitle(String)
        case setTheme(String)
    }

    let initialState: State

    init(themeBox: SharedBox<String> = SharedBox(wrappedValue: "light")) {
        initialState = State(themeBox: themeBox)
    }

    func reduce(_ state: inout State, intent: Intent) -> [Never] {
        switch intent {
        case .increment:
            state.count += 1
        case .noop:
            break
        case .setDraft(let text):
            state.draft = text
        case .setTitle(let title):
            state.title = title
        case .appendMessage(let msg):
            state.messages.append(msg)
        case .streamDelta(let delta):
            state.stream.isActive = true
            state.stream.liveText += delta
        case .setBadge(let badge):
            state.child.badge = badge
        case .setSubtitle(let subtitle):
            state.child.subtitle = subtitle
        case .setTheme(let theme):
            state.theme = theme
        }
        return []
    }
}

@MainActor
private func flushMainActor() async {
    for _ in 0..<5 {
        await Task.yield()
    }
}

@Suite("Zero-Macro Per-Field Observation & UIKit/AppKit observeState { ... }")
struct UIObservationTests {
    @Test("Zero-macro per-field tracking invalidates only observers reading changed stored or computed fields")
    @MainActor
    func perFieldTrackingWithoutMacros() async {
        let vm = ViewModel(UIChatLikeMachine())
        var titleRenders: [String] = []
        var canSendRenders: [Bool] = []
        var countRenders: [Int] = []
        var tokens: Set<ObservationToken> = []

        observeState {
            titleRenders.append(vm.title)
        }.store(in: &tokens)

        observeState {
            canSendRenders.append(vm.canSend)
        }.store(in: &tokens)

        observeState {
            countRenders.append(vm.count)
        }.store(in: &tokens)

        #expect(titleRenders == ["Chat"])
        #expect(canSendRenders == [false])
        #expect(countRenders == [0])

        // Mutating `count` must NOT wake up `title` or `canSend` observers.
        vm.send(.increment)
        await flushMainActor()
        #expect(countRenders == [0, 1])
        #expect(titleRenders == ["Chat"])
        #expect(canSendRenders == [false])

        // Typing first character flips computed `canSend` from false -> true, without waking `title` or `count`.
        vm.send(.setDraft("H"))
        await flushMainActor()
        #expect(canSendRenders == [false, true])
        #expect(titleRenders == ["Chat"])
        #expect(countRenders == [0, 1])

        // Typing a second character keeps `canSend == true`, so even `canSend` observer does NOT re-run!
        vm.send(.setDraft("Hi"))
        await flushMainActor()
        #expect(canSendRenders == [false, true])

        // Mutating `title` wakes ONLY `title` observer.
        vm.send(.setTitle("Plot"))
        await flushMainActor()
        #expect(titleRenders == ["Chat", "Plot"])
        #expect(canSendRenders == [false, true])
        #expect(countRenders == [0, 1])
    }

    @Test("Zero-macro tracking sees @ProofIgnored payloads, nested @ProofIgnored fields, and skips unrelated fields")
    @MainActor
    func proofIgnoredAndNestedPayloadTracking() async {
        let vm = ViewModel(UIChatLikeMachine())
        var messageCounts: [Int] = []
        var streamTexts: [String] = []
        var countRenders: [Int] = []
        var tokens: Set<ObservationToken> = []

        observeState {
            messageCounts.append(vm.messages.count)
        }.store(in: &tokens)

        observeState {
            streamTexts.append(vm.stream.liveText)
        }.store(in: &tokens)

        observeState {
            countRenders.append(vm.count)
        }.store(in: &tokens)

        vm.send(.appendMessage("Hello"))
        await flushMainActor()
        #expect(messageCounts == [0, 1])
        #expect(countRenders == [0])
        #expect(streamTexts == [""])

        // Stream delta mutates nested `@ProofIgnored` `liveText` inside `StreamBox` (`isActive` flips too, then stays
        // true).
        vm.send(.streamDelta("A"))
        await flushMainActor()
        vm.send(.streamDelta("B"))
        await flushMainActor()
        #expect(streamTexts == ["", "A", "AB"])
        #expect(countRenders == [0])
        #expect(messageCounts == [0, 1])
    }

    @Test("External and internal SharedBox writes wake only observers reading the shared field")
    @MainActor
    func sharedBoxGranularTracking() async {
        let themeBox = SharedBox(wrappedValue: "light")
        let vm = ViewModel(UIChatLikeMachine(themeBox: themeBox))
        var themes: [String] = []
        var counts: [Int] = []
        var tokens: Set<ObservationToken> = []

        observeState {
            themes.append(vm.theme)
        }.store(in: &tokens)

        observeState {
            counts.append(vm.count)
        }.store(in: &tokens)

        #expect(themes == ["light"])
        #expect(counts == [0])

        // External write to SharedBox wakes ONLY `theme` observer.
        themeBox.value = "dark"
        await flushMainActor()
        #expect(themes == ["light", "dark"])
        #expect(counts == [0])

        // Internal reducer write also wakes ONLY `theme` observer.
        vm.send(.setTheme("sepia"))
        await flushMainActor()
        #expect(themes == ["light", "dark", "sepia"])
        #expect(counts == [0])
    }

    @Test("No-op dispatches do not trigger Observation invalidation and same-turn mutations coalesce")
    @MainActor
    func noopSkipAndSameTurnCoalescing() async {
        let vm = ViewModel(UIChatLikeMachine())
        var wholeStateRenders = 0
        var countHistory: [Int] = []
        var tokens: Set<ObservationToken> = []

        observeState {
            _ = vm.state
            wholeStateRenders += 1
        }.store(in: &tokens)

        observeState {
            countHistory.append(vm.count)
        }.store(in: &tokens)

        #expect(wholeStateRenders == 1)
        #expect(countHistory == [0])

        // No-op intent must NOT trigger any invalidation.
        vm.send(.noop)
        await flushMainActor()
        #expect(wholeStateRenders == 1)
        #expect(countHistory == [0])

        // Five synchronous mutations in one turn coalesce into a single re-run seeing `5`.
        for _ in 0..<5 {
            vm.send(.increment)
        }
        await flushMainActor()
        #expect(countHistory == [0, 5])
        #expect(wholeStateRenders == 2)
    }

    @Test("ScopedViewModel chains preserve zero-macro per-field tracking and cancel stops immediately")
    @MainActor
    func scopedViewModelPerFieldTrackingAndCancel() async {
        let vm = ViewModel(UIChatLikeMachine())
        let childVM = vm.scope(state: \.child) { (badge: Int) in UIChatLikeMachine.Intent.setBadge(badge) }

        var badges: [Int] = []
        let token = observeState {
            badges.append(childVM.badge)
        }

        #expect(badges == [0])

        // Unrelated root or sibling child mutations must NOT wake `childVM.badge` observer.
        vm.send(.increment)
        vm.send(.setSubtitle("Updated"))
        await flushMainActor()
        #expect(badges == [0])

        // Mutating `badge` wakes it.
        childVM.send(3)
        await flushMainActor()
        #expect(badges == [0, 3])

        // Cancelling synchronously after a mutation suppresses the scheduled re-run.
        childVM.send(4)
        token.cancel()
        await flushMainActor()
        #expect(badges == [0, 3])
    }

    #if canImport(AppKit)
        @Test("NSViewController.observeState attaches to controller lifetime and stops automatically on deinit")
        @MainActor
        func appKitControllerAutoAttachedObserve() async {
            final class TestController: NSViewController {
                var observedCounts: [Int] = []
                func bind(_ vm: ViewModel<UIChatLikeMachine>, onRender: @escaping @MainActor (Int) -> Void) {
                    observeState { [weak self] in
                        let value = vm.count
                        self?.observedCounts.append(value)
                        onRender(value)
                    }
                }
            }

            let vm = ViewModel(UIChatLikeMachine())
            var delivered: [Int] = []
            var controller: TestController? = TestController()
            controller?.bind(vm) { delivered.append($0) }

            #expect(delivered == [0])
            vm.send(.increment)
            await flushMainActor()
            #expect(delivered == [0, 1])

            // Deallocating the controller cancels its attached observation automatically.
            controller = nil
            vm.send(.increment)
            await flushMainActor()
            #expect(delivered == [0, 1])
        }
    #endif
}
