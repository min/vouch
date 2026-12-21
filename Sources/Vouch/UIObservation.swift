import Foundation
import Observation

#if canImport(UIKit) && !os(watchOS)
    import ObjectiveC
    import UIKit
#elseif canImport(AppKit)
    import AppKit
    import ObjectiveC
#endif

// MARK: - Automatic Observation-Driven UI Observation (`observe { ... }`)

/// Tracks every `@Observable` property read inside `apply` — including ``ViewModel``,
/// ``ScopedViewModel``, ``StateSlice``, computed properties, `@ProofIgnored` fields, and
/// `@SharedValue` boxes — and re-runs `apply` on `@MainActor` whenever any accessed property changes.
///
/// Multiple mutations within the same `@MainActor` turn are coalesced into a single re-run.
/// Store the returned ``ObservationToken`` (for example via `.store(in: &observations)`) to keep
/// tracking active; cancelling or deallocating the token stops tracking immediately.
///
/// On `UIViewController`, `UIView`, `NSViewController`, and `NSView`, call `observeState { ... }`
/// directly as a method to attach the token to the view/controller's lifetime automatically.
/// Named `observeState` so it coexists cleanly with `UIKitNavigation.observe` and KVO `NSObject.observe`.
@MainActor
public func observeState(_ apply: @escaping @MainActor () -> Void) -> ObservationToken {
    let loop = ObservationLoop(apply: apply)
    let token = ObservationToken {
        loop.cancel()
    }
    loop.start()
    return token
}

@MainActor
private final class ObservationLoop {
    private let apply: @MainActor () -> Void
    private let cancelled = Locked(false)
    private let scheduled = Locked(false)

    init(apply: @escaping @MainActor () -> Void) {
        self.apply = apply
    }

    func start() {
        runTracked()
    }

    nonisolated func cancel() {
        cancelled.withLock { $0 = true }
    }

    private func runTracked() {
        guard !cancelled.withLock({ $0 }) else { return }
        scheduled.withLock { $0 = false }
        withObservationTracking {
            apply()
        } onChange: { [weak self] in
            guard let self, !self.cancelled.withLock({ $0 }) else { return }
            let shouldSchedule = scheduled.withLock { flag -> Bool in
                if flag { return false }
                flag = true
                return true
            }
            guard shouldSchedule else { return }
            Task { @MainActor [weak self] in
                guard let self, !self.cancelled.withLock({ $0 }) else { return }
                runTracked()
            }
        }
    }
}

#if (canImport(UIKit) && !os(watchOS)) || canImport(AppKit)
    @MainActor
    private enum AssociatedObservationKey {
        static var bag: UInt8 = 0
    }

    private final class AssociatedObservationBag: Sendable {
        private let tokens = Locked<[UUID: ObservationToken]>([:])

        func insert(_ token: ObservationToken, id: UUID) {
            tokens.withLock { $0[id] = token }
        }

        func remove(id: UUID) {
            tokens.withLock { _ = $0.removeValue(forKey: id) }
        }

        deinit {
            let remaining = tokens.withLock { dict -> [ObservationToken] in
                let values = Array(dict.values)
                dict.removeAll()
                return values
            }
            for token in remaining {
                token.cancel()
            }
        }
    }

    @MainActor
    private func observeAttached(
        to owner: AnyObject,
        _ apply: @escaping @MainActor () -> Void
    ) -> ObservationToken {
        let bag: AssociatedObservationBag
        if let existing = objc_getAssociatedObject(owner, &AssociatedObservationKey.bag) as? AssociatedObservationBag {
            bag = existing
        } else {
            let created = AssociatedObservationBag()
            objc_setAssociatedObject(owner, &AssociatedObservationKey.bag, created, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
            bag = created
        }

        let entryID = UUID()
        let loop = ObservationLoop(apply: apply)
        let token = ObservationToken { [weak bag] in
            loop.cancel()
            bag?.remove(id: entryID)
        }
        bag.insert(token, id: entryID)
        loop.start()
        return token
    }
#endif

#if canImport(UIKit) && !os(watchOS)
    @MainActor
    public extension UIViewController {
        /// Tracks every `@Observable` property read inside `apply` (including ``ViewModel`` and
        /// ``ScopedViewModel`` fields) and re-runs `apply` on `@MainActor` whenever any accessed
        /// property changes.
        ///
        /// The observation stays alive for the lifetime of this view controller and cancels
        /// automatically on `deinit`, or earlier via the returned ``ObservationToken``.
        @discardableResult
        func observeState(_ apply: @escaping @MainActor () -> Void) -> ObservationToken {
            observeAttached(to: self, apply)
        }
    }

    @MainActor
    public extension UIView {
        /// Tracks every `@Observable` property read inside `apply` (including ``ViewModel`` and
        /// ``ScopedViewModel`` fields) and re-runs `apply` on `@MainActor` whenever any accessed
        /// property changes.
        ///
        /// The observation stays alive for the lifetime of this view and cancels automatically
        /// on `deinit`, or earlier via the returned ``ObservationToken``.
        @discardableResult
        func observeState(_ apply: @escaping @MainActor () -> Void) -> ObservationToken {
            observeAttached(to: self, apply)
        }
    }

#elseif canImport(AppKit)
    @MainActor
    public extension NSViewController {
        /// Tracks every `@Observable` property read inside `apply` (including ``ViewModel`` and
        /// ``ScopedViewModel`` fields) and re-runs `apply` on `@MainActor` whenever any accessed
        /// property changes.
        ///
        /// The observation stays alive for the lifetime of this view controller and cancels
        /// automatically on `deinit`, or earlier via the returned ``ObservationToken``.
        @discardableResult
        func observeState(_ apply: @escaping @MainActor () -> Void) -> ObservationToken {
            observeAttached(to: self, apply)
        }
    }

    @MainActor
    public extension NSView {
        /// Tracks every `@Observable` property read inside `apply` (including ``ViewModel`` and
        /// ``ScopedViewModel`` fields) and re-runs `apply` on `@MainActor` whenever any accessed
        /// property changes.
        ///
        /// The observation stays alive for the lifetime of this view and cancels automatically
        /// on `deinit`, or earlier via the returned ``ObservationToken``.
        @discardableResult
        func observeState(_ apply: @escaping @MainActor () -> Void) -> ObservationToken {
            observeAttached(to: self, apply)
        }
    }
#endif
