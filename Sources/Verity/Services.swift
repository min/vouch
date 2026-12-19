import Foundation

// MARK: - Task-Local Dependency Injection (@Service / withServices)

/// Protocol declaring a dependency key with a production `liveValue` and a test/preview `testValue`.
///
/// ```swift
/// enum APIClientKey: ServiceKey {
///     static let liveValue: any APIClient = LiveAPIClient()
///     static let testValue: any APIClient = MockAPIClient()
/// }
///
/// extension ServiceValues {
///     var apiClient: any APIClient {
///         get { self[APIClientKey.self] }
///         set { self[APIClientKey.self] = newValue }
///     }
/// }
/// ```
public protocol ServiceKey: Sendable {
    associatedtype Value: Sendable
    static var liveValue: Value { get }
    static var testValue: Value { get }
}

public extension ServiceKey {
    static var testValue: Value {
        liveValue
    }
}

/// Task-local container of injected services, isolated cleanly per Swift Concurrency task tree.
public struct ServiceValues: Sendable {
    @TaskLocal public static var current = Self()

    private var overrides: [ObjectIdentifier: any Sendable] = [:]
    private var useTestValues: Bool

    public init(useTestValues: Bool = Self.isRunningUnderTests) {
        self.useTestValues = useTestValues
    }

    public subscript<K: ServiceKey>(key: K.Type) -> K.Value {
        get {
            if let existing = overrides[ObjectIdentifier(key)] as? K.Value {
                return existing
            }
            return useTestValues ? K.testValue : K.liveValue
        }
        set {
            overrides[ObjectIdentifier(key)] = newValue
        }
    }

    public static var isRunningUnderTests: Bool {
        let info = ProcessInfo.processInfo
        let env = info.environment
        let name = info.processName.lowercased()
        return env["XCTestConfigurationFilePath"] != nil
            || env["XCTestBundlePath"] != nil
            || env["SWIFT_TESTING_ENABLED"] != nil
            || name.contains("xctest")
            || name.contains("testing-helper")
            || info.arguments.contains(where: { $0.contains(".xctest") || $0 == "--testing-library" })
            || NSClassFromString("XCTestCase") != nil
    }
}

/// Built-in ``ServiceKey`` for ``VerityClock`` (defaults to ``LiveClock`` in production and
/// ``ImmediateClock`` under tests).
public enum VerityClockKey: ServiceKey {
    public static var liveValue: any VerityClock {
        LiveClock()
    }

    public static var testValue: any VerityClock {
        ImmediateClock()
    }
}

/// Injectable dismiss handler allowing child features to dismiss themselves via `@Service(\.dismiss)`
/// without every parent wiring a custom delegate intent.
public struct DismissEffect: Sendable {
    private let handler: @Sendable () async -> Void

    public init(_ handler: @escaping @Sendable () async -> Void = {}) {
        self.handler = handler
    }

    public func callAsFunction() async {
        await handler()
    }
}

/// Built-in ``ServiceKey`` for ``DismissEffect``.
public enum DismissServiceKey: ServiceKey {
    public static var liveValue: DismissEffect {
        DismissEffect()
    }

    public static var testValue: DismissEffect {
        DismissEffect()
    }
}

public extension ServiceValues {
    var clock: any VerityClock {
        get { self[VerityClockKey.self] }
        set { self[VerityClockKey.self] = newValue }
    }

    var dismiss: DismissEffect {
        get { self[DismissServiceKey.self] }
        set { self[DismissServiceKey.self] = newValue }
    }
}

/// Convenience helper binding a child dismiss closure into `@Service(\.dismiss)` for `operation`.
public func withDismiss<R>(
    _ handler: @escaping @Sendable () async -> Void,
    operation: () throws -> R
) rethrows -> R {
    try withServices({ $0.dismiss = DismissEffect(handler) }, operation: operation)
}

/// Property wrapper reading a task-local dependency from ``ServiceValues/current``.
///
/// ```swift
/// @Service(\.clock) var clock
/// ```
@propertyWrapper
public struct Service<Value: Sendable>: Sendable {
    private let keyPath: KeyPath<ServiceValues, Value> & Sendable

    public init(_ keyPath: KeyPath<ServiceValues, Value> & Sendable) {
        self.keyPath = keyPath
    }

    public var wrappedValue: Value {
        ServiceValues.current[keyPath: keyPath]
    }
}

/// Runs `operation` with task-locally overridden services — safe for parallel tests and SwiftUI Previews.
public func withServices<R>(
    _ update: (inout ServiceValues) -> Void,
    operation: () throws -> R
) rethrows -> R {
    var copy = ServiceValues.current
    update(&copy)
    return try ServiceValues.$current.withValue(copy, operation: operation)
}

// Async variant of ``withServices(_:operation:)`` preserving overrides across all structured child tasks.
#if compiler(>=6.2)
    public nonisolated(nonsending) func withServices<R>(
        _ update: (inout ServiceValues) -> Void,
        operation: nonisolated(nonsending) () async throws -> R
    ) async rethrows -> R {
        var copy = ServiceValues.current
        update(&copy)
        return try await ServiceValues.$current.withValue(copy, operation: operation)
    }
#else
    public func withServices<R>(
        _ update: (inout ServiceValues) -> Void,
        isolation: isolated (any Actor)? = #isolation,
        operation: () async throws -> R
    ) async rethrows -> R {
        var copy = ServiceValues.current
        update(&copy)
        return try await ServiceValues.$current.withValue(copy, operation: operation, isolation: isolation)
    }
#endif
