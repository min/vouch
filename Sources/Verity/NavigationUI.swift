import Foundation

#if canImport(SwiftUI)
    import SwiftUI
#endif

/// Identifiable wrapper around a ``ScopedViewModel`` suitable for SwiftUI `.sheet(item:)`,
/// `.popover(item:)`, `.fullScreenCover(item:)`, and `.navigationDestination(item:)`.
public struct PresentedViewModel<
    State: Equatable & Sendable,
    Intent: Hashable & Sendable
>: Identifiable {
    public let id: AnyHashable
    public let viewModel: ScopedViewModel<State, Intent>

    public init(id: AnyHashable, viewModel: ScopedViewModel<State, Intent>) {
        self.id = id
        self.viewModel = viewModel
    }
}

// MARK: - Dynamic Scoping on ViewModel

public extension ViewModel {
    /// Returns a focused ``ScopedViewModel`` when `statePath` is currently non-nil, or `nil` otherwise.
    ///
    /// Caches the last non-nil child value so SwiftUI dismissal animations that read `state` for one
    /// extra frame after the parent sets the optional to `nil` never trap.
    func scopeIfPresent<ChildState: Equatable & Sendable, ChildIntent: Hashable & Sendable>(
        state statePath: KeyPath<M.State, ChildState?>,
        intent embedIntent: @escaping @Sendable (ChildIntent) -> M.Intent
    ) -> ScopedViewModel<ChildState, ChildIntent>? {
        guard let initial = state[keyPath: statePath] else { return nil }
        let cache = StateCache(initial)
        return ScopedViewModel(
            getState: { [weak self] in
                if let current = self?.state[keyPath: statePath] {
                    cache.last = current
                }
                return cache.last
            },
            send: { [weak self] childIntent in
                guard let self else {
                    return IntentHandle(id: UUID(), cancel: {}, isRunning: { false }, wait: {})
                }
                return send(embedIntent(childIntent))
            },
            cancel: { [weak self] childIntent in
                self?.cancel(embedIntent(childIntent))
            },
            observe: { [weak self] deliverInitial, onFinish, handler in
                guard let self else {
                    onFinish?()
                    return ObservationToken {}
                }
                return observe(statePath, deliverInitial: deliverInitial, onFinish: onFinish) { maybeChild in
                    if let child = maybeChild {
                        cache.last = child
                        handler(child)
                    }
                }
            }
        )
    }

    /// Returns a ``ScopedViewModel`` when the enum at `enumPath` currently matches `stateLens`.
    func scopeIfCase<
        EnumState: Equatable & Sendable,
        ChildState: Equatable & Sendable,
        ChildIntent: Hashable & Sendable
    >(
        state enumPath: KeyPath<M.State, EnumState>,
        case stateLens: CaseLens<EnumState, ChildState>,
        intent embedIntent: @escaping @Sendable (ChildIntent) -> M.Intent
    ) -> ScopedViewModel<ChildState, ChildIntent>? {
        guard let initial = stateLens.extract(state[keyPath: enumPath]) else { return nil }
        let cache = StateCache(initial)
        return ScopedViewModel(
            getState: { [weak self] in
                if let self, let current = stateLens.extract(state[keyPath: enumPath]) {
                    cache.last = current
                }
                return cache.last
            },
            send: { [weak self] childIntent in
                guard let self else {
                    return IntentHandle(id: UUID(), cancel: {}, isRunning: { false }, wait: {})
                }
                return send(embedIntent(childIntent))
            },
            cancel: { [weak self] childIntent in
                self?.cancel(embedIntent(childIntent))
            },
            observe: { [weak self] deliverInitial, onFinish, handler in
                guard let self else {
                    onFinish?()
                    return ObservationToken {}
                }
                return observe(enumPath, deliverInitial: deliverInitial, onFinish: onFinish) { enumValue in
                    if let child = stateLens.extract(enumValue) {
                        cache.last = child
                        handler(child)
                    }
                }
            }
        )
    }

    /// Returns a ``ScopedViewModel`` for the element with `id` inside an ``IdentifiedList``, or `nil` if absent.
    func scopeElement<ChildState: Identifiable & Hashable & Sendable, ChildIntent: Hashable & Sendable>(
        id: ChildState.ID,
        in listPath: KeyPath<M.State, IdentifiedList<ChildState>>,
        intent embedIntent: @escaping @Sendable (ChildState.ID, ChildIntent) -> M.Intent
    ) -> ScopedViewModel<ChildState, ChildIntent>? where ChildState.ID: Hashable & Sendable {
        guard let initial = state[keyPath: listPath][id: id] else { return nil }
        let cache = StateCache(initial)
        return ScopedViewModel(
            getState: { [weak self] in
                if let current = self?.state[keyPath: listPath][id: id] {
                    cache.last = current
                }
                return cache.last
            },
            send: { [weak self] childIntent in
                guard let self else {
                    return IntentHandle(id: UUID(), cancel: {}, isRunning: { false }, wait: {})
                }
                return send(embedIntent(id, childIntent))
            },
            cancel: { [weak self] childIntent in
                self?.cancel(embedIntent(id, childIntent))
            },
            observe: { [weak self] deliverInitial, onFinish, handler in
                guard let self else {
                    onFinish?()
                    return ObservationToken {}
                }
                var lastSeen: ChildState? = deliverInitial ? nil : initial
                return observe(deliverInitial: deliverInitial, onFinish: onFinish) { newState in
                    if let current = newState[keyPath: listPath][id: id],
                       !PresentationContext.isUnchanged(lastSeen, current) {
                        lastSeen = current
                        cache.last = current
                        handler(current)
                    }
                }
            }
        )
    }

    /// Projects every element in an ``IdentifiedList`` into an array of `(id, ScopedViewModel)` pairs.
    func scopeForEach<ChildState: Identifiable & Hashable & Sendable, ChildIntent: Hashable & Sendable>(
        state listPath: KeyPath<M.State, IdentifiedList<ChildState>>,
        intent embedIntent: @escaping @Sendable (ChildState.ID, ChildIntent) -> M.Intent
    ) -> [PresentedViewModel<ChildState, ChildIntent>] where ChildState.ID: Hashable & Sendable {
        state[keyPath: listPath].compactMap { element in
            guard let childVM = scopeElement(id: element.id, in: listPath, intent: embedIntent) else {
                return nil
            }
            return PresentedViewModel(id: AnyHashable(element.id), viewModel: childVM)
        }
    }

    /// Projects a ``NavigationPathState`` stack element by ``StackElementID`` into a ``ScopedViewModel``.
    func scopeStackElement<Element: Hashable & Sendable, ElementIntent: Hashable & Sendable>(
        id: StackElementID,
        in stackPath: KeyPath<M.State, NavigationPathState<Element>>,
        intent embedIntent: @escaping @Sendable (StackElementID, ElementIntent) -> M.Intent
    ) -> ScopedViewModel<Element, ElementIntent>? {
        guard let initial = state[keyPath: stackPath][id: id] else { return nil }
        let cache = StateCache(initial)
        return ScopedViewModel(
            getState: { [weak self] in
                if let current = self?.state[keyPath: stackPath][id: id] {
                    cache.last = current
                }
                return cache.last
            },
            send: { [weak self] childIntent in
                guard let self else {
                    return IntentHandle(id: UUID(), cancel: {}, isRunning: { false }, wait: {})
                }
                return send(embedIntent(id, childIntent))
            },
            cancel: { [weak self] childIntent in
                self?.cancel(embedIntent(id, childIntent))
            },
            observe: { [weak self] deliverInitial, onFinish, handler in
                guard let self else {
                    onFinish?()
                    return ObservationToken {}
                }
                var lastSeen: Element? = deliverInitial ? nil : initial
                return observe(deliverInitial: deliverInitial, onFinish: onFinish) { newState in
                    if let current = newState[keyPath: stackPath][id: id],
                       !PresentationContext.isUnchanged(lastSeen, current) {
                        lastSeen = current
                        cache.last = current
                        handler(current)
                    }
                }
            }
        )
    }

    #if canImport(SwiftUI)
        /// Two-way SwiftUI `Binding` for `.sheet(item:)`, `.popover(item:)`, `.fullScreenCover(item:)`,
        /// or `.navigationDestination(item:)` backed by an optional child state slice.
        func presentationBinding<ChildState: Equatable & Sendable, ChildIntent: Hashable & Sendable>(
            state statePath: KeyPath<M.State, ChildState?>,
            intent embedIntent: @escaping @Sendable (ChildIntent) -> M.Intent,
            onDismiss dismissIntent: M.Intent,
            identity: @escaping @MainActor (ChildState) -> AnyHashable = { _ in AnyHashable("presented") }
        ) -> Binding<PresentedViewModel<ChildState, ChildIntent>?> {
            Binding(
                get: {
                    guard let childState = self.state[keyPath: statePath],
                          let childVM = self.scopeIfPresent(state: statePath, intent: embedIntent) else {
                        return nil
                    }
                    return PresentedViewModel(id: identity(childState), viewModel: childVM)
                },
                set: { newValue in
                    if newValue == nil, self.state[keyPath: statePath] != nil {
                        self.send(dismissIntent)
                    }
                }
            )
        }

        /// Two-way SwiftUI `Binding<[StackElementID]>` for `NavigationStack(path:)` backed by
        /// a ``NavigationPathState`` on `M.State`. Automatically dispatches `popToCount` on back-button pops.
        func stackPathBinding(
            state stackPath: KeyPath<M.State, NavigationPathState<some Hashable & Sendable>>,
            popToCount makePopIntent: @escaping @MainActor (Int) -> M.Intent
        ) -> Binding<[StackElementID]> {
            Binding(
                get: { self.state[keyPath: stackPath].ids },
                set: { newIDs in
                    let currentCount = self.state[keyPath: stackPath].count
                    if newIDs.count < currentCount {
                        self.send(makePopIntent(newIDs.count))
                    }
                }
            )
        }
    #endif
}
