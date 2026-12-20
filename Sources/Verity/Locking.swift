import Foundation

#if canImport(os)
    import os
#else
    import Synchronization
#endif

/// Minimal `Sendable` lock-protected state container used across the runtime.
///
/// Backed by `OSAllocatedUnfairLock` on Apple platforms and by `Synchronization.Mutex` elsewhere, so the
/// module needs neither `@unchecked Sendable` nor `nonisolated(unsafe)` on any platform.
final class Locked<State: Sendable>: Sendable {
    #if canImport(os)
        private let lock: OSAllocatedUnfairLock<State>

        init(_ initial: State) {
            lock = OSAllocatedUnfairLock(initialState: initial)
        }

        func withLock<R: Sendable>(_ body: @Sendable (inout State) throws -> R) rethrows -> R {
            try lock.withLock(body)
        }
    #else
        private let mutex: Mutex<State>

        init(_ initial: State) {
            mutex = Mutex(initial)
        }

        func withLock<R: Sendable>(_ body: @Sendable (inout State) throws -> R) rethrows -> R {
            try mutex.withLock { try body(&$0) }
        }
    #endif
}
